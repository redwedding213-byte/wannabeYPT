import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import '../app_state.dart';
import '../download_file.dart';
import '../models.dart';
import '../main.dart' show kBrand, yptCardColor, yptCard2Color, yptGrey300, yptGrey400, yptGrey500, yptGrey600, yptPanelColor;
import 'timer_view.dart' show fmtMs;
import 'stats_view.dart' show fmtHM;
import 'member_profile_page.dart';
import 'active_study_components.dart';

/// Group room in the shape of the official YPT app: bottom tabs for
/// Home (the member desk grid), Attendance (the week table), Rankings
/// (daily / weekly) and Invite (QR + link).
///
/// "Studying" comes from the server's own live flag (`dl.is`), the
/// member-level `im` flag is true for everyone and means nothing. A live
/// member's timer is their completed total plus the running session
/// (now − `dl.st`), exactly what the official app shows.
class GroupRoomScreen extends StatefulWidget {
  final Group group;
  // A chat toast click opens the room straight on the Chat tab.
  final int initialTab;
  const GroupRoomScreen({super.key, required this.group, this.initialTab = 0});
  @override
  State<GroupRoomScreen> createState() => _GroupRoomScreenState();
}

class _GroupRoomScreenState extends State<GroupRoomScreen> {
  List<GroupMember>? _members;
  bool _error = false;
  Timer? _ticker;
  Timer? _refresher;
  Timer? _earlyRefresh;

  int _tab = 0;
  String _rankMode = 'Daily';

  // Chat tab state (5th tab). Polling runs only while the chat tab
  // is open, a web tab stays open, so background polling is a real
  // cost, and the timer is cancelled on leaving the tab or screen,
  // same discipline as the room's other timers.
  List<ChatMessage>? _chatMessages;
  bool _chatLoading = false;
  bool _chatError = false;
  bool _chatTried = false;
  String? _chatDiag;
  String? _chatNotice;
  Timer? _chatPoll;
  bool _chatPollRunning = false;
  bool _chatSending = false;
  bool _uploadingImage = false;
  final _chatCtrl = TextEditingController();
  final _chatScroll = ScrollController();
  bool _chatScrolledOnce = false;
  bool _showStickers = false;
  bool _showEmojis = false;
  List<StickerSet>? _stickerSets;
  bool _stickersLoading = false;
  int _stickerSetIdx = 0;
  final Set<int> _reacting = {};

  // Weekly data (Attendance + weekly Rankings) comes from the group
  // ranks route: type=week anchored on the week's Monday gives week
  // totals, and one type=day call per day gives the attendance table.
  // The members endpoint ignores dates entirely, never use it here.
  bool _weekLoading = false;
  bool _weekTried = false;
  bool _weekRankOk = false;
  bool _attOk = false;
  List<GroupMember> _weekMembers = [];
  List<DateTime> _weekDays = [];

  Map<String, GroupMember> get _weekByNick =>
      {for (final m in _weekMembers) m.nickname: m};
  Map<String, int> _weekTotals = {};
  Map<String, Map<String, int>> _weekDaily = {};

  // Monthly data: one type=month ranks call anchored on the 1st of
  // the month, same route as the week call. Totals only, no
  // attendance table, the month view is a ranking list.
  bool _monthLoading = false;
  bool _monthTried = false;
  bool _monthRankOk = false;
  List<GroupMember> _monthMembers = [];
  Map<String, int> _monthTotals = {};

  Map<String, GroupMember> get _monthByNick =>
      {for (final m in _monthMembers) m.nickname: m};

  @override
  void initState() {
    super.initState();
    // Remember the open room so a browser refresh can land back here.
    SharedPreferences.getInstance().then((sp) {
      sp.setInt('openGroupId', widget.group.id);
      sp.setInt('openGroupAt', DateTime.now().millisecondsSinceEpoch);
    });
    // The background chat poller skips this group while the room is
    // open, so a message you are already looking at never toasts.
    context.read<AppState>().chatRoomOpenGroupId = widget.group.id;
    // Opening the room marks the group read, so the Groups tab
    // badge clears at once.
    context.read<AppState>().markGroupRead(widget.group.id);
    _tab = widget.initialTab;
    if (_tab == 4) _startChatPoll();
    _load();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && (_members?.any((m) => m.isLive) ?? false)) {
        setState(() {});
      }
    });
    // One quick re-poll so live members light up fast, then settle to 20 s.
    _earlyRefresh = Timer(const Duration(seconds: 8), () {
      _load(silent: true);
    });
    _refresher = Timer.periodic(const Duration(seconds: 20), (_) {
      _load(silent: true);
    });
  }

  @override
  void dispose() {
    SharedPreferences.getInstance().then((sp) {
      sp.remove('openGroupId');
      sp.remove('openGroupAt');
    });
    _ticker?.cancel();
    _refresher?.cancel();
    _earlyRefresh?.cancel();
    _stopChatPoll();
    // Leaving the room: hand the group back to the background
    // poller, with a fresh baseline so messages from while the
    // room was open never toast after the fact.
    final st = context.read<AppState>();
    if (st.chatRoomOpenGroupId == widget.group.id) {
      st.chatRoomOpenGroupId = null;
    }
    // Leaving the room: mark read up to the newest message the
    // room displayed, so messages read here never linger as
    // unread on the Groups tab.
    final maxChatId = _chatMessages
        ?.where((m) => m.id > 0)
        .map((m) => m.id)
        .fold<int>(0, (a, b) => a > b ? a : b);
    st.markGroupRead(widget.group.id, upToId: maxChatId);
    st.clearChatBaseline(widget.group.id);
    _chatCtrl.dispose();
    _chatScroll.dispose();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    try {
      final list =
          await context.read<AppState>().fetchMembers(widget.group.id);
      if (!mounted) return;
      // Official order: most time first.
      final now = DateTime.now();
      list.sort(
          (a, b) => b.liveDisplayMs(now).compareTo(a.liveDisplayMs(now)));
      setState(() {
        _members = list;
        _error = false;
      });
    } catch (_) {
      if (!mounted) return;
      if (_members == null && !silent) setState(() => _error = true);
    }
  }

  int _displayMs(GroupMember m) => m.liveDisplayMs(DateTime.now());

  void _selectTab(int i) {
    setState(() => _tab = i);
    if (i == 4) {
      _startChatPoll();
    } else {
      _stopChatPoll();
    }
    if ((i == 1 || (i == 2 && _rankMode == 'Weekly')) && !_weekTried) {
      _loadWeek();
    }
    if (i == 2 && _rankMode == 'Monthly' && !_monthTried) {
      _loadMonth();
    }
  }

  Future<void> _loadWeek() async {
    if (_weekTried || _weekLoading) return;
    _weekLoading = true;
    if (mounted) setState(() {});
    final st = context.read<AppState>();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final monday = today.subtract(Duration(days: today.weekday - 1));
    final days = <DateTime>[];
    for (var i = 0; i < 7; i++) {
      final d = monday.add(Duration(days: i));
      if (d.isAfter(today)) break;
      days.add(d);
    }
    // Week totals: one ranks call anchored on Monday, the only date
    // the server accepts for type=week (today's date returns empty).
    var rankOk = false;
    var weekMembers = <GroupMember>[];
    final totals = <String, int>{};
    try {
      weekMembers = await st.fetchGroupRanks(
          widget.group.id, AppState.dateStr(monday), 'week');
      for (final m in weekMembers) {
        totals[m.nickname] = m.studyMs;
      }
      rankOk = weekMembers.isNotEmpty;
    } catch (_) {}
    // Attendance: one type=day ranks call per day. If every day comes
    // back identical to today while today is non-zero, the server
    // ignored the dates, show the honest fallback instead of a table
    // that repeats today seven times.
    var attOk = false;
    final daily = <String, Map<String, int>>{};
    try {
      final perDay = <String, List<GroupMember>>{};
      for (final d in days) {
        perDay[AppState.dateStr(d)] = await st.fetchGroupRanks(
            widget.group.id, AppState.dateStr(d), 'day');
      }
      var identical = days.length > 1;
      if (identical) {
        final ref = perDay[AppState.dateStr(days.last)]!;
        for (final d in days) {
          final list = perDay[AppState.dateStr(d)]!;
          if (list.length != ref.length) {
            identical = false;
            break;
          }
          final map = {for (final m in list) m.nickname: m.studyMs};
          for (final m in ref) {
            if (map[m.nickname] != m.studyMs) {
              identical = false;
              break;
            }
          }
          if (!identical) break;
        }
      }
      final todaySum =
          (perDay[AppState.dateStr(today)] ?? const <GroupMember>[])
              .fold(0, (a, m) => a + m.studyMs);
      attOk = !(identical && todaySum > 0);
      if (attOk) {
        for (final d in days) {
          final key = AppState.dateStr(d);
          for (final m in perDay[key]!) {
            daily.putIfAbsent(m.nickname, () => {})[key] = m.studyMs;
          }
        }
        // Week call empty/failed? Sum the days for the totals instead.
        if (!rankOk) {
          daily.forEach((nick, byDay) {
            totals[nick] = byDay.values.fold(0, (a, v) => a + v);
          });
          rankOk = totals.isNotEmpty;
        }
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _weekDays = days;
      _weekTotals = totals;
      _weekDaily = daily;
      _weekMembers = weekMembers;
      _weekRankOk = rankOk;
      _attOk = attOk;
      _weekTried = true;
      _weekLoading = false;
    });
  }

  Future<void> _loadMonth() async {
    if (_monthTried || _monthLoading) return;
    _monthLoading = true;
    if (mounted) setState(() {});
    final st = context.read<AppState>();
    final now = DateTime.now();
    final first = DateTime(now.year, now.month, 1);
    var rankOk = false;
    var monthMembers = <GroupMember>[];
    final totals = <String, int>{};
    try {
      // Month totals: one ranks call anchored on the 1st, the only
      // date the server accepts for type=month (Desky anchors the
      // same way). Members the server omits simply do not appear.
      monthMembers = await st.fetchGroupRanks(
          widget.group.id, AppState.dateStr(first), 'month');
      for (final m in monthMembers) {
        totals[m.nickname] = m.studyMs;
      }
      rankOk = monthMembers.isNotEmpty;
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _monthTotals = totals;
      _monthMembers = monthMembers;
      _monthRankOk = rankOk;
      _monthTried = true;
      _monthLoading = false;
    });
  }

  /// Shake-all nudges every member, so it always asks first.
  /// Success and failure both show the server's real answer, a
  /// rejection surfaces its `m` message instead of a generic error.
  Future<void> _confirmShakeAll(BuildContext context) async {
    // Capture these before the awaits: using `context` across an
    // async gap is what the linter flags, and the State's `mounted`
    // does not guard it.
    final api = context.read<AppState>().api;
    final from = context.read<AppState>().user?.nickname ?? '';
    final messenger = ScaffoldMessenger.of(context);
    final send = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: yptCardColor(context),
        title: const Text('Shake all members?'),
        content: const Text(
            'Everyone in this group gets a nudge to get back to studying.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(d).pop(false),
            child:
                Text('Cancel', style: TextStyle(color: yptGrey400(context))),
          ),
          TextButton(
            onPressed: () => Navigator.of(d).pop(true),
            child: const Text('Shake all', style: TextStyle(color: kBrand)),
          ),
        ],
      ),
    );
    if (send != true || !mounted) return;
    try {
      await api.shakeAllMembers(widget.group.id, from: from);
      if (!mounted) return;
      messenger.showSnackBar(
        const SnackBar(
            content: Text('Shake sent to everyone!'),
            backgroundColor: kBrand),
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(content: Text(e.toString()), backgroundColor: Colors.red),
      );
    }
  }

  void _showInfo() {
    final g = widget.group;
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: yptCardColor(context),
        title: Text(g.title, style: const TextStyle(fontSize: 16)),
        content: SingleChildScrollView(
          child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (g.slogan.isNotEmpty) ...[
              Text(g.slogan, style: TextStyle(color: yptGrey300(context))),
              const SizedBox(height: 12),
            ],
            Text('Category: ${g.category}',
                style: TextStyle(color: yptGrey400(context), fontSize: 13)),
            const SizedBox(height: 4),
            Text('Owner: ${g.owner}',
                style: TextStyle(color: yptGrey400(context), fontSize: 13)),
            const SizedBox(height: 4),
            Text('Members: ${g.memberCount}',
                style: TextStyle(color: yptGrey400(context), fontSize: 13)),
          ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  String _fmtDuration(Duration d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.inHours}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
  }

  void _pickSubject(AppState st) {
    final subjects = st.user?.subjects ?? const <Subject>[];
    if (subjects.isEmpty) return;
    showModalBottomSheet(
      context: context,
      backgroundColor: yptPanelColor(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (bCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 18, vertical: 8),
                child: Text('Select Subject',
                    style:
                        TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
              ),
              for (final s in subjects)
                ListTile(
                  leading: Container(
                    width: 22,
                    height: 22,
                    decoration:
                        BoxDecoration(color: s.color, shape: BoxShape.circle),
                  ),
                  title: Text(s.title, style: const TextStyle(fontSize: 14)),
                  trailing: Text(fmtMs(st.subjectStudyMs(s))),
                  onTap: () {
                    Navigator.pop(bCtx);
                    st.startTimer(s);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  PreferredSizeWidget _roomAppBar(AppState st, Group g) {
    if (!st.studying) {
      return AppBar(
        elevation: 0,
        centerTitle: true,
        title: Text(g.title,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        actions: [
          IconButton(
            tooltip: 'Shake all members',
            icon: const Icon(Icons.notifications_active_outlined),
            onPressed: () => _confirmShakeAll(context),
          ),
          IconButton(
            tooltip: 'Group info',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _showInfo,
          ),
        ],
      );
    }

    final sub = st.activeSubject;
    final subTime = sub != null
        ? Duration(
            milliseconds:
                st.subjectStudyMs(sub) + st.elapsed.inMilliseconds)
        : st.elapsed;

    return AppBar(
      elevation: 0,
      automaticallyImplyLeading: false,
      title: InkWell(
        onTap: () => _pickSubject(st),
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                sub?.title ?? 'freestyle',
                style:
                    const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
              ),
              const SizedBox(width: 8),
              Text(
                _fmtDuration(subTime),
                style: TextStyle(
                  color: yptGrey400(context),
                  fontSize: 13,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        IconButton(
          tooltip: 'Switch subject',
          icon: const Icon(Icons.swap_horiz, size: 21),
          onPressed: () => _pickSubject(st),
        ),
        IconButton(
          tooltip: 'Shake all members',
          icon: const Icon(Icons.notifications_active_outlined, size: 21),
          onPressed: () => _confirmShakeAll(context),
        ),
        IconButton(
          tooltip: 'View mode',
          icon: const Icon(Icons.aspect_ratio, size: 20),
          onPressed: () {},
        ),
        IconButton(
          tooltip: 'Features',
          icon: const Icon(Icons.grid_view, size: 21),
          onPressed: () => showYptFeaturesMenu(context),
        ),
      ],
    );
  }

  Widget _studyHeader(AppState st) {
    final liveTotalMs = st.todayStudyMs + st.elapsed.inMilliseconds;
    final pomoOn = st.pomoOn;

    return Container(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 14),
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        border: Border(bottom: BorderSide(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.08))),
      ),
      child: pomoOn
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                PomodoroDialWidget(
                  elapsed: st.elapsed,
                  phaseLeft: st.phaseLeft,
                  focusMinutes: st.focusMin,
                  size: 64,
                ),
                const SizedBox(width: 18),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Text(
                        'Remaining time',
                        style: TextStyle(
                          color: yptGrey400(context),
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _fmtDuration(st.phaseLeft),
                        style: const TextStyle(
                          fontSize: 32,
                          fontWeight: FontWeight.w300,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(height: 4),
                      InkWell(
                        onTap: () => BreakLogDialog.show(
                          context,
                          duration: st.elapsed,
                          onStop: () => st.stopTimer(),
                        ),
                        borderRadius: BorderRadius.circular(14),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 4),
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: const Icon(Icons.pause,
                              size: 18, color: Colors.white),
                        ),
                      ),
                    ],
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const YptDeskWidget(studying: true, width: 38, height: 26),
                    const SizedBox(height: 3),
                    Text(
                      fmtMs(liveTotalMs),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: kBrand,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Current focus time',
                        style: TextStyle(
                          color: yptGrey400(context),
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Text(
                            _fmtDuration(st.elapsed),
                            style: const TextStyle(
                              fontSize: 32,
                              fontWeight: FontWeight.w300,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(width: 14),
                          InkWell(
                            onTap: () => BreakLogDialog.show(
                              context,
                              duration: st.elapsed,
                              onStop: () => st.stopTimer(),
                            ),
                            borderRadius: BorderRadius.circular(14),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 5),
                              decoration: BoxDecoration(
                                color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: const Icon(Icons.pause,
                                  size: 18, color: Colors.white),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const YptDeskWidget(studying: true, width: 38, height: 26),
                    const SizedBox(height: 3),
                    Text(
                      fmtMs(liveTotalMs),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: kBrand,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ],
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final g = widget.group;
    final myNick = st.user?.nickname;
    final members = _members;
    final liveCount = members?.where((m) => m.isLive).length ?? 0;

    if (st.studying) {
      return Scaffold(
        appBar: _roomAppBar(st, g),
        body: Column(
          children: [
            _studyHeader(st),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
              child: Row(
                children: [
                  Text(
                    g.title,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$liveCount members Studying',
                    style: const TextStyle(
                      fontSize: 12,
                      color: kBrand,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.more_horiz, size: 18),
                    color: yptGrey500(context),
                    onPressed: _showInfo,
                  ),
                ],
              ),
            ),
            Expanded(child: _body(members, myNick)),
            StudyBottomDock(onHome: () => Navigator.of(context).pop()),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: _roomAppBar(st, g),
      body: Column(
        children: [
          Expanded(
            child: switch (_tab) {
              1 => _attendanceTab(myNick),
              2 => _rankingsTab(myNick),
              3 => _inviteTab(),
              4 => _chatTab(),
              _ => _homeTab(members, myNick, liveCount),
            },
          ),
          _tabBar(),
        ],
      ),
    );
  }

  Widget _tabBar() {
    final items = <(IconData, IconData, String)>[
      (Icons.home_outlined, Icons.home, 'Home'),
      (Icons.fact_check_outlined, Icons.fact_check, 'Attendance'),
      (Icons.leaderboard_outlined, Icons.leaderboard, 'Rankings'),
      (Icons.qr_code_outlined, Icons.qr_code, 'Invite'),
      (Icons.chat_bubble_outline, Icons.chat_bubble, 'Chat'),
    ];
    return Container(
      decoration: BoxDecoration(
        color: yptCardColor(context),
        border: Border(top: BorderSide(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.1))),
      ),
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++)
            Expanded(
              child: InkWell(
                onTap: () => _selectTab(i),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(_tab == i ? items[i].$2 : items[i].$1,
                          size: 21,
                          color: _tab == i ? kBrand : yptGrey500(context)),
                      const SizedBox(height: 2),
                      Text(items[i].$3,
                          style: TextStyle(
                              fontSize: 10.5,
                              color: _tab == i ? kBrand : yptGrey500(context),
                              fontWeight: _tab == i
                                  ? FontWeight.w700
                                  : FontWeight.w500)),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ── Home tab: intro bar + studying count + desk grid ─────────────
  Widget _homeTab(List<GroupMember>? members, String? myNick, int liveCount) {
    final g = widget.group;
    return Column(
      children: [
        // Group introduction / rules bar
        Container(
          margin: const EdgeInsets.fromLTRB(14, 4, 14, 12),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
              color: yptCardColor(context), borderRadius: BorderRadius.circular(10)),
          child: Row(
            children: [
              const Icon(Icons.campaign_outlined, size: 17, color: kBrand),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  g.slogan.isNotEmpty ? g.slogan : 'Group introduction/rules',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: yptGrey300(context), fontSize: 13),
                ),
              ),
              Icon(Icons.chevron_right, size: 18, color: yptGrey600(context)),
            ],
          ),
        ),
        // Studying count + refresh
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: [
              RichText(
                text: TextSpan(
                  style: const TextStyle(fontSize: 13),
                  children: [
                    TextSpan(
                        text: 'Studying ',
                        style: TextStyle(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.7))),
                    TextSpan(
                      text: '$liveCount members',
                      style: const TextStyle(
                          color: kBrand, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              InkWell(
                onTap: () => _load(silent: true),
                borderRadius: BorderRadius.circular(11),
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                      color: yptCard2Color(context), shape: BoxShape.circle),
                  child: Icon(Icons.refresh,
                      size: 13, color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.7)),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Expanded(child: _body(members, myNick)),
      ],
    );
  }

  Widget _body(List<GroupMember>? members, String? myNick) {
    if (members == null) {
      if (_error) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Could not load members',
                  style: TextStyle(color: Colors.redAccent)),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => _load(),
                icon: const Icon(Icons.refresh),
                label: const Text('Retry'),
              ),
            ],
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }
    if (members.isEmpty) {
      return Center(
        child: Text('No members visible (private group)',
            style: TextStyle(color: yptGrey600(context))),
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 18),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 235,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
        childAspectRatio: 1.85,
      ),
      itemCount: members.length,
      itemBuilder: (_, i) {
        final m = members[i];
        final me = myNick != null && m.nickname == myNick;
        return _MemberTile(
          member: m,
          studying: m.isLive,
          displayMs: _displayMs(m),
          isMe: me,
          onTap: () {
            if (me) {
              final st = context.read<AppState>();
              if (st.studying) {
                BreakLogDialog.show(
                  context,
                  duration: st.elapsed,
                  onStop: () => st.stopTimer(),
                );
              } else {
                _pickSubject(st);
              }
            } else {
              showMemberProfile(context,
                  member: m, groupId: widget.group.id, isMe: me);
            }
          },
        );
      },
    );
  }

  // ── Attendance tab: the week table ───────────────────────────────
  Widget _attendanceTab(String? myNick) {
    if (_weekLoading || !_weekTried) {
      return const Center(child: CircularProgressIndicator());
    }
    if (!_attOk) return _weekUnavailable();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final monday = today.subtract(Duration(days: today.weekday - 1));
    final sunday = monday.add(const Duration(days: 6));
    final sorted = _weekTotals.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final myRank = sorted.indexWhere((e) => e.key == myNick);
    final presentTotal = sorted.fold(0, (a, e) => a + e.value);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            const Text('Attendance',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const Spacer(),
            Text(
                '${DateFormat('M/d').format(monday)} ~ ${DateFormat('M/d').format(sunday)} · Weekly',
                style: TextStyle(color: yptGrey400(context), fontSize: 12)),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Text(
                myRank >= 0 ? 'My rank · Ranked #${myRank + 1}' : 'My rank · -',
                style: const TextStyle(
                    color: kBrand, fontWeight: FontWeight.w600, fontSize: 13)),
            const Spacer(),
            Text('Group week total ${fmtHM(presentTotal)}',
                style: TextStyle(color: yptGrey400(context), fontSize: 12)),
          ],
        ),
        const SizedBox(height: 12),
        for (var i = 0; i < sorted.length; i++)
          _attendanceRow(i + 1, sorted[i].key, sorted[i].value,
              isMe: sorted[i].key == myNick),
      ],
    );
  }

  Widget _attendanceRow(int rank, String nick, int weekMs,
      {required bool isMe}) {
    final daily = _weekDaily[nick] ?? const <String, int>{};
    var present = 0;
    for (final d in _weekDays) {
      if ((daily[AppState.dateStr(d)] ?? 0) > 0) present++;
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: yptCardColor(context),
        borderRadius: BorderRadius.circular(10),
        border: isMe
            ? Border.all(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.3))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 12,
                backgroundColor: rank <= 3 ? kBrand : Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.12),
                child: Text('$rank',
                    style: TextStyle(
                        fontSize: 10.5,
                        color: rank <= 3 ? Colors.white : (Theme.of(context).brightness == Brightness.light ? Colors.grey[700] : Colors.grey[300]),
                        fontWeight: FontWeight.bold)),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(nick,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontWeight:
                            isMe ? FontWeight.bold : FontWeight.w500)),
              ),
              Text(fmtMs(weekMs),
                  style: const TextStyle(
                      fontFeatures: [FontFeature.tabularFigures()])),
              const SizedBox(width: 8),
              Text('$present d',
                  style: TextStyle(color: yptGrey500(context), fontSize: 11.5)),
            ],
          ),
          const SizedBox(height: 7),
          Wrap(
            spacing: 10,
            children: [
              for (final d in _weekDays)
                Text(
                  '${DateFormat('E').format(d)[0]} ${fmtHM(daily[AppState.dateStr(d)] ?? 0)}',
                  style: TextStyle(
                      fontSize: 10.5,
                      color: (daily[AppState.dateStr(d)] ?? 0) > 0
                          ? yptGrey300(context)
                          : yptGrey600(context),
                      fontFeatures: const [FontFeature.tabularFigures()]),
                ),
            ],
          ),
        ],
      ),
    );
  }

  // ── Rankings tab: daily (live) + weekly ──────────────────────────
  Widget _rankingsTab(String? myNick) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
          child: Row(
            children: [
              const Text('Rankings',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const Spacer(),
              ChoiceChip(
                label: const Text('Daily'),
                selected: _rankMode == 'Daily',
                onSelected: (_) => setState(() => _rankMode = 'Daily'),
              ),
              const SizedBox(width: 8),
              ChoiceChip(
                label: const Text('Weekly'),
                selected: _rankMode == 'Weekly',
                onSelected: (_) {
                  setState(() => _rankMode = 'Weekly');
                  if (!_weekTried) _loadWeek();
                },
              ),
              const SizedBox(width: 8),
              ChoiceChip(
                label: const Text('Monthly'),
                selected: _rankMode == 'Monthly',
                onSelected: (_) {
                  setState(() => _rankMode = 'Monthly');
                  if (!_monthTried) _loadMonth();
                },
              ),
            ],
          ),
        ),
        Expanded(
          child: _rankMode == 'Daily'
              ? _dailyRankings(myNick)
              : _rankMode == 'Weekly'
                  ? _weeklyRankings(myNick)
                  : _monthlyRankings(myNick),
        ),
      ],
    );
  }

  Widget _dailyRankings(String? myNick) {
    final members = _members;
    if (members == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final now = DateTime.now();
    final sorted = [...members]
      ..sort((a, b) => b.liveDisplayMs(now).compareTo(a.liveDisplayMs(now)));
    final total = sorted.fold(0, (a, m) => a + m.liveDisplayMs(now));
    final avg = sorted.isEmpty ? 0 : total ~/ sorted.length;
    final myRank = sorted.indexWhere((m) => m.nickname == myNick);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
      children: [
        Row(
          children: [
            Text('Total time ${fmtMs(total)}',
                style: TextStyle(color: yptGrey400(context), fontSize: 12.5)),
            const SizedBox(width: 14),
            Text('Average time ${fmtMs(avg)}',
                style: TextStyle(color: yptGrey400(context), fontSize: 12.5)),
            const Spacer(),
            if (myRank >= 0)
              Text('My rank #${myRank + 1}',
                  style: const TextStyle(
                      color: kBrand,
                      fontWeight: FontWeight.w600,
                      fontSize: 12.5)),
          ],
        ),
        const SizedBox(height: 10),
        for (var i = 0; i < sorted.length; i++)
          _rankRow(i + 1, sorted[i].nickname, sorted[i].liveDisplayMs(now),
              live: sorted[i].isLive,
              category: sorted[i].category,
              isMe: sorted[i].nickname == myNick),
      ],
    );
  }

  Widget _weeklyRankings(String? myNick) {
    if (_weekLoading || !_weekTried) {
      return const Center(child: CircularProgressIndicator());
    }
    if (!_weekRankOk) return _weekUnavailable();
    final now = DateTime.now();
    final byNick = _weekByNick;
    final sorted = _weekTotals.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final total = sorted.fold(0, (a, e) => a + e.value);
    final avg = sorted.isEmpty ? 0 : total ~/ sorted.length;
    final myRank = sorted.indexWhere((e) => e.key == myNick);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
      children: [
        Row(
          children: [
            Text('Week total ${fmtMs(total)}',
                style: TextStyle(color: yptGrey400(context), fontSize: 12.5)),
            const SizedBox(width: 14),
            Text('Average ${fmtMs(avg)}',
                style: TextStyle(color: yptGrey400(context), fontSize: 12.5)),
            const Spacer(),
            if (myRank >= 0)
              Text('My rank #${myRank + 1}',
                  style: const TextStyle(
                      color: kBrand,
                      fontWeight: FontWeight.w600,
                      fontSize: 12.5)),
          ],
        ),
        const SizedBox(height: 10),
        for (var i = 0; i < sorted.length; i++)
          _rankRow(
              i + 1,
              sorted[i].key,
              byNick[sorted[i].key]?.liveDisplayMs(now) ?? sorted[i].value,
              live: byNick[sorted[i].key]?.isLive ?? false,
              category: byNick[sorted[i].key]?.category ?? '',
              isMe: sorted[i].key == myNick),
      ],
    );
  }

  Widget _monthlyRankings(String? myNick) {
    if (_monthLoading || !_monthTried) {
      return const Center(child: CircularProgressIndicator());
    }
    if (!_monthRankOk) return _monthUnavailable();
    final now = DateTime.now();
    final byNick = _monthByNick;
    final sorted = _monthTotals.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final total = sorted.fold(0, (a, e) => a + e.value);
    final avg = sorted.isEmpty ? 0 : total ~/ sorted.length;
    final myRank = sorted.indexWhere((e) => e.key == myNick);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
      children: [
        Row(
          children: [
            Text('Month total ${fmtMs(total)}',
                style: TextStyle(color: yptGrey400(context), fontSize: 12.5)),
            const SizedBox(width: 14),
            Text('Average ${fmtMs(avg)}',
                style: TextStyle(color: yptGrey400(context), fontSize: 12.5)),
            const Spacer(),
            if (myRank >= 0)
              Text('My rank #${myRank + 1}',
                  style: const TextStyle(
                      color: kBrand,
                      fontWeight: FontWeight.w600,
                      fontSize: 12.5)),
          ],
        ),
        const SizedBox(height: 10),
        for (var i = 0; i < sorted.length; i++)
          _rankRow(
              i + 1,
              sorted[i].key,
              byNick[sorted[i].key]?.liveDisplayMs(now) ?? sorted[i].value,
              live: byNick[sorted[i].key]?.isLive ?? false,
              category: byNick[sorted[i].key]?.category ?? '',
              isMe: sorted[i].key == myNick),
      ],
    );
  }

  Widget _rankRow(int rank, String nick, int ms,
      {required bool live, required String category, required bool isMe}) {
    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: yptCardColor(context),
        borderRadius: BorderRadius.circular(10),
        border: isMe
            ? Border.all(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.3))
            : null,
      ),
      child: Row(
        children: [
          SizedBox(
            width: 26,
            child: Text('$rank',
                style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: rank <= 3 ? kBrand : yptGrey400(context))),
          ),
          if (live) ...[
            Container(
              width: 7,
              height: 7,
              decoration:
                  const BoxDecoration(color: kBrand, shape: BoxShape.circle),
            ),
            const SizedBox(width: 7),
          ],
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(nick,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontWeight:
                              isMe ? FontWeight.bold : FontWeight.w500,
                          color: live ? kBrand : null)),
                ),
                if (category.isNotEmpty) ...[
                  const SizedBox(width: 7),
                  Text(category,
                      style:
                          TextStyle(fontSize: 10.5, color: yptGrey500(context))),
                ],
              ],
            ),
          ),
          Text(fmtMs(ms),
              style: TextStyle(
                  color: live ? kBrand : yptGrey300(context),
                  fontFeatures: const [FontFeature.tabularFigures()])),
        ],
      ),
    );
  }

  Widget _weekUnavailable() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Weekly data could not be loaded from the server right now. Daily rankings work as usual, try again in a bit.',
              textAlign: TextAlign.center,
              style: TextStyle(color: yptGrey400(context), fontSize: 13),
            ),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              onPressed: () {
                setState(() => _weekTried = false);
                _loadWeek();
              },
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('Check again'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _monthUnavailable() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Monthly data could not be loaded from the server right now. Daily and weekly rankings work as usual, try again in a bit.',
              textAlign: TextAlign.center,
              style: TextStyle(color: yptGrey400(context), fontSize: 13),
            ),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              onPressed: () {
                setState(() => _monthTried = false);
                _loadMonth();
              },
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('Check again'),
            ),
          ],
        ),
      ),
    );
  }

  // ── Chat tab: messages, reactions, stickers, image URLs ────────
  // Better than the official app's chat, same classic foundation:
  // roomier bubbles, day separators, readable names and times.
  String? get _myNick => context.read<AppState>().user?.nickname;

  int get _myId {
    // The signed-in id parsed from sign-in/reload first: the members
    // list may not be loaded yet when the chat tab first renders, so
    // relying on it alone left _myId at 0 and own messages looked
    // like someone else's. Members-list lookup stays as fallback.
    final id = context.read<AppState>().user?.userId ?? 0;
    if (id > 0) return id;
    final nick = _myNick;
    if (nick == null || nick.isEmpty) return 0;
    for (final m in _members ?? const <GroupMember>[]) {
      if (m.nickname == nick) return m.userId;
    }
    return 0;
  }

  bool _isOwn(ChatMessage m) {
    if (_myId > 0 && m.senderId == _myId) return true;
    final nick = _myNick;
    if (nick == null || nick.isEmpty) return false;
    // Trimmed, case-insensitive: a phone-sent message can carry a
    // sender name that differs from the web nickname in case or
    // spacing, and that alone used to put own messages on the left
    // in grey. (Ishu Kr, points 1, 2, 9, 18.)
    return m.senderName.trim().toLowerCase() == nick.trim().toLowerCase();
  }

  void _startChatPoll() {
    if (_chatPollRunning) return;
    _chatPollRunning = true;
    // Always refresh on entering the tab, silently after the first load.
    _loadChat(silent: _chatTried);
    _chatPoll = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted || _tab != 4 || _chatSending) return;
      _loadChat(silent: true);
    });
  }

  void _stopChatPoll() {
    _chatPoll?.cancel();
    _chatPoll = null;
    _chatPollRunning = false;
  }

  Future<void> _loadChat({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() {
        _chatLoading = true;
        _chatError = false;
      });
    }
    try {
      final res =
          await context.read<AppState>().api.fetchChatMessages(widget.group.id);
      if (!mounted) return;
      final msgs = [...res.messages]
        ..sort((a, b) => a.sentAt.compareTo(b.sentAt));
      // A reload confirms optimistic temps (negative ids): drop them
      // unless a send is still in flight, so no duplicates appear.
      final temps = _chatSending
          ? (_chatMessages?.where((m) => m.id < 0).toList() ??
              const <ChatMessage>[])
          : const <ChatMessage>[];
      String? diag;
      if (msgs.isEmpty && res.httpOk) {
        final hasListKey = res.rawKeys.contains('m') ||
            res.rawKeys.contains('messages');
        diag = res.serverMessage ??
            (hasListKey
                ? null
                : 'Server returned keys: ${res.rawKeys.join(', ')}');
      }
      setState(() {
        _chatMessages = [...msgs, ...temps];
        _chatLoading = false;
        _chatError = !res.httpOk;
        _chatTried = true;
        _chatDiag = diag;
      });
      // First successful load always lands on the newest messages;
      // later loads only follow if the user is already near the bottom.
      _maybeScrollChatToBottom(force: !_chatScrolledOnce);
      _chatScrolledOnce = true;
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _chatLoading = false;
        _chatError = true;
      });
    }
  }

  void _maybeScrollChatToBottom({bool force = false}) {
    if (force) {
      _jumpChatToBottomStable(0);
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScroll.hasClients) return;
      final pos = _chatScroll.position;
      final nearBottom = pos.pixels >= pos.maxScrollExtent - 200;
      if (nearBottom) {
        if (pos.maxScrollExtent > 0) _chatScroll.jumpTo(pos.maxScrollExtent);
      }
    });
  }

  /// Forced jump to the newest message, repeated over frames. A
  /// lazy ListView only builds the visible rows plus a small cache,
  /// so maxScrollExtent is an estimate that grows as more rows
  /// build: one jump lands partway down a long history (days back),
  /// and the user has to scroll again and again. Jumping again
  /// each frame until the extent stops growing lands on the latest
  /// message, like the official app.
  void _jumpChatToBottomStable(int attempt) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScroll.hasClients) return;
      final pos = _chatScroll.position;
      if (pos.maxScrollExtent <= 0) return;
      _chatScroll.jumpTo(pos.maxScrollExtent);
      if (attempt < 15) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_chatScroll.hasClients) return;
          final p = _chatScroll.position;
          if (p.pixels < p.maxScrollExtent - 1) {
            _jumpChatToBottomStable(attempt + 1);
          }
        });
      }
    });
  }

  Future<void> _sendChat({
    String text = '',
    String? stickerUrl,
    String? imageUrl,
  }) async {
    final nick = _myNick ?? '';
    if (_chatSending) return;
    if (text.trim().isEmpty && stickerUrl == null && imageUrl == null) {
      return;
    }
    final temp = ChatMessage(
      id: -DateTime.now().millisecondsSinceEpoch,
      senderId: _myId,
      senderName: nick,
      studiconId: 0,
      text: text.isNotEmpty ? text : (imageUrl != null ? 'Photo' : ''),
      // Display through the same-origin path so the optimistic bubble
      // loads inline (the CDN hosts send no CORS headers). The send
      // payload below still carries the original hosted URL.
      stickerUrl:
          stickerUrl != null ? sameOriginCdnUrl(stickerUrl) : null,
      imageUrl: imageUrl != null ? sameOriginCdnUrl(imageUrl) : null,
      sentAt: DateTime.now(),
    );
    setState(() {
      _chatMessages = [...?_chatMessages, temp];
      _chatSending = true;
      _chatNotice = null;
    });
    _chatCtrl.clear();
    _maybeScrollChatToBottom(force: true);
    final sent = await context.read<AppState>().api.sendChatMessage(
          groupId: widget.group.id,
          nickname: nick,
          // The group's real category STRING, never Desky's int 0.
          category: widget.group.category,
          userId: _myId,
          message: temp.text,
          stickerUrl: stickerUrl,
          imageUrl: imageUrl,
        );
    if (!mounted) return;
    setState(() => _chatSending = false);
    if (sent == null) {
      setState(() {
        _chatMessages =
            _chatMessages?.where((m) => m.id != temp.id).toList();
        _chatNotice =
            'Could not send that message, check connection and try again.';
      });
      return;
    }
    await _loadChat(silent: true);
    _maybeScrollChatToBottom(force: true);
  }

  Future<void> _toggleReaction(ChatMessage m, String emoji) async {
    if (_reacting.contains(m.id)) return;
    final myId = _myId;
    final reacted =
        myId > 0 && (m.reactions[emoji] ?? const []).contains(myId);
    final original = Map<String, List<int>>.from(m.reactions);
    final updated = Map<String, List<int>>.from(m.reactions);
    if (myId > 0) {
      if (reacted) {
        final list = [...(updated[emoji] ?? const <int>[])]..remove(myId);
        if (list.isEmpty) {
          updated.remove(emoji);
        } else {
          updated[emoji] = list;
        }
      } else {
        updated[emoji] = [...(updated[emoji] ?? []), myId];
      }
    }
    setState(() {
      _reacting.add(m.id);
      _chatMessages = _chatMessages
          ?.map((x) => x.id == m.id ? x.copyWith(reactions: updated) : x)
          .toList();
    });
    final ok = await context.read<AppState>().api.sendChatReaction(
          groupId: widget.group.id,
          messageId: m.id,
          emoji: emoji,
        );
    if (!mounted) return;
    setState(() => _reacting.remove(m.id));
    if (!ok) {
      // The server never stored it: drop the optimistic reaction
      // at once, so the web UI never shows a reaction the official
      // app will not.
      setState(() {
        _chatMessages = _chatMessages
            ?.map((x) => x.id == m.id ? x.copyWith(reactions: original) : x)
            .toList();
        _chatNotice = 'Could not send that reaction, try again.';
      });
      return;
    }
    await _loadChat(silent: true);
    if (!mounted) return;
    // The reload is the truth: if the server's fresh list does
    // not carry the reaction, it was not stored and the official
    // app will never show it, so say so instead of leaving a
    // silent miss. Only checked when the reload worked and our
    // own id is known.
    if (!_chatError && myId > 0) {
      final fresh =
          _chatMessages?.where((x) => x.id == m.id).toList() ?? const [];
      final hasMe = fresh.isNotEmpty &&
          (fresh.first.reactions[emoji] ?? const []).contains(myId);
      if (hasMe == reacted) {
        setState(() => _chatNotice =
            'That reaction did not stick on the server, so the official app will not show it.');
      }
    }
  }

  void _showReactionPicker(ChatMessage m) {
    const emojis = ['👍', '❤️', '🔥', '😂', '😮', '😢', '😡'];
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: yptCardColor(context),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 8, vertical: 14),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 4,
              children: [
                for (final e in emojis)
                  InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _toggleReaction(m, e);
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Text(e, style: const TextStyle(fontSize: 26)),
                    ),
                  ),
              ],
            ),
            // Copy sits here because bubble text is now selectable:
            // on a phone, long-press selects the text directly, so
            // this is the PC path to copy a message. (Ishu Kr, point 4.)
            if (m.text.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () async {
                  Navigator.of(ctx).pop();
                  await Clipboard.setData(ClipboardData(text: m.text));
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Message copied')),
                  );
                },
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.copy, size: 16),
                      SizedBox(width: 8),
                      Text('Copy message', style: TextStyle(fontSize: 13)),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _loadStickers() async {
    if (_stickerSets != null || _stickersLoading) return;
    setState(() => _stickersLoading = true);
    final sets = await context.read<AppState>().api.fetchStickerSets();
    if (!mounted) return;
    setState(() {
      _stickerSets = sets;
      _stickersLoading = false;
      _stickerSetIdx = 0;
    });
  }

  void _showImageOptionsDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: yptCardColor(context),
        title: const Text('Send an image', style: TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Upload a photo'),
              subtitle: const Text('Choose a photo from your device'),
              onTap: () {
                Navigator.of(ctx).pop();
                _pickAndSendImage();
              },
            ),
            ListTile(
              leading: const Icon(Icons.link_outlined),
              title: const Text('Paste image URL'),
              subtitle: const Text('Send a photo from a web link'),
              onTap: () {
                Navigator.of(ctx).pop();
                _showImageUrlDialog();
              },
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  Future<void> _pickAndSendImage() async {
    if (_chatSending || _uploadingImage) return;
    XFile? picked;
    try {
      picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    } catch (_) {
      if (!mounted) return;
      setState(() => _chatNotice =
          'Could not pick that photo, try again.');
      return;
    }
    if (picked == null || !mounted) return;
    final bytes = await picked.readAsBytes();
    if (!mounted) return;
    setState(() {
      _uploadingImage = true;
      _chatNotice = 'Uploading photo...';
    });
    final url = await context.read<AppState>().api.uploadChatImage(
          groupId: widget.group.id,
          bytes: bytes,
          filename: picked.name,
        );
    if (!mounted) return;
    setState(() => _uploadingImage = false);
    if (url == null) {
      setState(() => _chatNotice =
          'Photo upload failed, check connection and try again.');
      return;
    }
    await _sendChat(imageUrl: url);
  }

  void _submitImageUrl(String raw) {
    final url = raw.trim();
    if (url.isEmpty) return;
    if (isLocalFilePath(url)) {
      setState(() => _chatNotice =
          'That looks like a file on your device. Use Upload a photo to send it.');
      return;
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      setState(() => _chatNotice =
          'Paste a web link starting with http or https, or use Upload a photo for a file on your device.');
      return;
    }
    _sendChat(imageUrl: url);
  }

  void _showImageUrlDialog() {
    final ctrl = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: yptCardColor(context),
        title: const Text('Send an image', style: TextStyle(fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: 'Paste an image URL',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) {
            Navigator.of(ctx).pop();
            _submitImageUrl(ctrl.text);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              _submitImageUrl(ctrl.text);
            },
            child: const Text('Send'),
          ),
        ],
      ),
    );
  }

  Widget _chatTab() {
    return Column(
      children: [
        if (_chatNotice != null)
          Container(
            margin: const EdgeInsets.fromLTRB(14, 8, 14, 0),
            padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
                color: yptCardColor(context), borderRadius: BorderRadius.circular(10)),
            child: Row(
              children: [
                Expanded(
                  child: Text(_chatNotice!,
                      style: TextStyle(color: yptGrey300(context), fontSize: 12.5)),
                ),
                InkWell(
                  onTap: () => setState(() => _chatNotice = null),
                  child: Icon(Icons.close, size: 16, color: yptGrey500(context)),
                ),
              ],
            ),
          ),
        Expanded(child: _chatList()),
        if (_showStickers) _stickerPanel(),
        if (_showEmojis) _emojiPanel(),
        _composer(),
      ],
    );
  }

  Widget _chatList() {
    final msgs = _chatMessages;
    if (msgs == null) {
      if (_chatLoading) {
        return const Center(child: CircularProgressIndicator());
      }
      if (_chatError) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Could not load chat',
                  style: TextStyle(color: Colors.redAccent)),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => _loadChat(),
                icon: const Icon(Icons.refresh),
                label: const Text('Retry'),
              ),
            ],
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }
    if (msgs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _chatDiag ??
                    'No messages yet, say hi.',
                textAlign: TextAlign.center,
                style: TextStyle(color: yptGrey400(context), fontSize: 13.5),
              ),
              if (_chatDiag != null) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: () => _loadChat(),
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('Reload'),
                ),
              ],
            ],
          ),
        ),
      );
    }
    // Chronological, newest at bottom, with day separators.
    final rows = <Widget>[];
    DateTime? lastDay;
    for (final m in msgs) {
      final day = DateTime(m.sentAt.year, m.sentAt.month, m.sentAt.day);
      if (lastDay == null || day != lastDay) {
        rows.add(_daySeparator(day));
        lastDay = day;
      }
      rows.add(_chatRow(m));
    }
    return ListView(
      controller: _chatScroll,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      children: rows,
    );
  }

  Widget _daySeparator(DateTime day) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = today.subtract(const Duration(days: 1));
    final label = day == today
        ? 'Today'
        : day == yesterday
            ? 'Yesterday'
            : DateFormat('MMM d, y').format(day);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
              color: yptCard2Color(context), borderRadius: BorderRadius.circular(12)),
          child: Text(label,
              style: TextStyle(color: yptGrey400(context), fontSize: 11.5)),
        ),
      ),
    );
  }

  Widget _chatRow(ChatMessage m) {
    final own = _isOwn(m);
    if (m.isNotice) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: Text(m.text,
              textAlign: TextAlign.center,
              style: TextStyle(color: yptGrey500(context), fontSize: 12)),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment:
            own ? MainAxisAlignment.end : MainAxisAlignment.start,
        children: [
          if (!own) ...[
            _chatAvatar(m),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Column(
              crossAxisAlignment:
                  own ? CrossAxisAlignment.end : CrossAxisAlignment.start,
              children: [
                if (!own)
                  Padding(
                    padding: const EdgeInsets.only(left: 2, bottom: 3),
                    child: Text(m.senderName,
                        style: TextStyle(
                            color: yptGrey400(context),
                            fontSize: 12,
                            fontWeight: FontWeight.w600)),
                  ),
                GestureDetector(
                  onSecondaryTap: () => _showReactionPicker(m),
                  child: InkWell(
                    onLongPress: () => _showReactionPicker(m),
                    borderRadius: BorderRadius.circular(16),
                    child: _chatBubble(m, own),
                  ),
                ),
                if (m.reactions.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Wrap(
                      spacing: 5,
                      children: [
                        for (final e in m.reactions.entries)
                          _reactionPill(e.key, e.value),
                      ],
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(top: 3, left: 2, right: 2),
                  child: Text(DateFormat('HH:mm').format(m.sentAt),
                      style: TextStyle(
                          color: yptGrey600(context), fontSize: 10.5)),
                ),
              ],
            ),
          ),
          if (own) const SizedBox(width: 8),
        ],
      ),
    );
  }

  Widget _reactionPill(String emoji, List<int> userIds) {
    final self = _myId > 0 && userIds.contains(_myId);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: self ? kBrand.withValues(alpha: 0.25) : yptCard2Color(context),
        borderRadius: BorderRadius.circular(11),
        border: self ? Border.all(color: kBrand) : null,
      ),
      child: Text('$emoji ${userIds.length}',
          style: const TextStyle(fontSize: 11.5)),
    );
  }

  Widget _chatAvatar(ChatMessage m) {
    if (m.studiconId > 0) {
      return ClipOval(
        child: Image.network(
          studiconUrl(m.studiconId, 'mini.png'),
          width: 32,
          height: 32,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _initialCircle(m.senderName),
        ),
      );
    }
    return _initialCircle(m.senderName);
  }

  Widget _initialCircle(String name) {
    final ch = name.isNotEmpty ? name[0].toUpperCase() : '?';
    return CircleAvatar(
      radius: 16,
      backgroundColor: yptCard2Color(context),
      child: Text(ch,
          style: TextStyle(color: yptGrey300(context), fontSize: 14)),
    );
  }

  String _imageLabel(String url) {
    try {
      final segments = Uri.parse(url).pathSegments;
      if (segments.isNotEmpty) return segments.last;
    } catch (_) {}
    return url;
  }

  /// A failed image never shows as an empty broken box: the bubble
  /// names the problem, shows the file name, and opens the link on tap.
  Widget _imageLoadFallback(String url, bool own) {
    final dim = own
        ? Colors.white70
        : yptGrey500(context);
    return InkWell(
      onTap: () async {
        final uri = Uri.tryParse(url);
        if (uri != null) {
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
      },
      child: Container(
        width: 220,
        padding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.broken_image, size: 20, color: dim),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Image could not be loaded',
                    style:
                        TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _imageLabel(url),
              style: TextStyle(fontSize: 11.5, color: dim),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 2),
            Text(
              'Tap to open the link',
              style: TextStyle(fontSize: 11.5, color: dim),
            ),
          ],
        ),
      ),
    );
  }

  /// Full-screen viewer for a chat photo: the full image with pinch
  /// and pan zoom, plus actions to open it in a new tab, save it, or
  /// copy its link. The inline bubble stays a small cropped preview;
  /// tapping it is the only way to see the whole photo. The URL is
  /// resolved to absolute form for the actions, so copy and save work
  /// outside the app too. The image itself still loads through the
  /// same-origin CDN path, and a failed load shows the fallback text.
  Future<void> _showImageViewer(String url) async {
    final absolute = Uri.base.resolve(url).toString();
    final label = _imageLabel(url);
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (d) => Dialog(
        backgroundColor: Colors.black,
        insetPadding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 12),
                    child: Text(
                      label,
                      style: const TextStyle(
                          color: Colors.white70, fontSize: 12),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(d).pop(),
                  icon: const Icon(Icons.close, color: Colors.white70),
                  tooltip: 'Close',
                ),
              ],
            ),
            Flexible(
              child: InteractiveViewer(
                minScale: 0.5,
                maxScale: 4,
                child: Image.network(
                  url,
                  fit: BoxFit.contain,
                  errorBuilder: (_, __, ___) => const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('Image could not be loaded',
                        style: TextStyle(color: Colors.white70)),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 10),
              child: Wrap(
                spacing: 8,
                children: [
                  TextButton.icon(
                    onPressed: () async {
                      final uri = Uri.tryParse(absolute);
                      if (uri != null) {
                        await launchUrl(uri,
                            mode: LaunchMode.externalApplication);
                      }
                    },
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: const Text('Open in new tab'),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      downloadFile(absolute, label);
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                            content: Text('Saving image...')),
                      );
                    },
                    icon: const Icon(Icons.download, size: 16),
                    label: const Text('Save'),
                  ),
                  TextButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(
                          ClipboardData(text: absolute));
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                              content: Text('Image link copied')),
                        );
                      }
                    },
                    icon: const Icon(Icons.link, size: 16),
                    label: const Text('Copy link'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _chatBubble(ChatMessage m, bool own) {
    final bg = own ? kBrand : yptCard2Color(context);
    final fg = own ? Colors.white : (Theme.of(context).brightness == Brightness.light ? Colors.grey[800] : Colors.grey[100]);
    Widget content;
    if (m.isSticker) {
      content = Image.network(
        m.stickerUrl!,
        height: 140,
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) => Icon(Icons.broken_image,
            size: 40, color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.54)),
      );
    } else if (m.isImage) {
      content = ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: GestureDetector(
          onTap: () => _showImageViewer(m.displayImageUrl!),
          child: Stack(
            children: [
              Image.network(
                m.displayImageUrl!,
                height: 180,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) =>
                    _imageLoadFallback(m.displayImageUrl!, own),
              ),
              Positioned(
                right: 6,
                bottom: 6,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.black45,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Icon(Icons.zoom_in,
                      size: 16, color: Colors.white),
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      // SelectableText, not plain Text: chat text could not be
      // selected or copied at all before. (Ishu Kr, point 4.)
      // On a phone, long-press now starts text selection, which is
      // the point of this change; the reaction picker still opens
      // on right-click on PC, and from the Copy action inside it.
      content = SelectableText(m.text,
          style: TextStyle(color: fg, fontSize: 14.5, height: 1.35));
    }
    return Container(
      constraints: const BoxConstraints(maxWidth: 280),
      padding: m.isSticker
          ? const EdgeInsets.all(2)
          : const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
      decoration: BoxDecoration(
        color: m.isSticker ? Colors.transparent : bg,
        borderRadius: BorderRadius.circular(16),
      ),
      child: content,
    );
  }

  Widget _stickerPanel() {
    final sets = _stickerSets;
    return Container(
      height: 230,
      decoration: BoxDecoration(
        color: yptCardColor(context),
        border: Border(top: BorderSide(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.1))),
      ),
      child: _stickersLoading || sets == null
          ? const Center(child: CircularProgressIndicator())
          : sets.isEmpty
              ? Center(
                  child: Text('No sticker sets available',
                      style: TextStyle(color: yptGrey500(context), fontSize: 13)),
                )
              : Column(
                  children: [
                    SizedBox(
                      height: 46,
                      child: ListView.builder(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 6),
                        itemCount: sets.length,
                        itemBuilder: (_, i) {
                          final s = sets[i];
                          final sel = i == _stickerSetIdx;
                          return Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ChoiceChip(
                              label: Text(s.title),
                              selected: sel,
                              onSelected: (_) =>
                                  setState(() => _stickerSetIdx = i),
                            ),
                          );
                        },
                      ),
                    ),
                    Expanded(
                      child: GridView.builder(
                        padding: const EdgeInsets.all(10),
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 4,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                        ),
                        itemCount: sets[_stickerSetIdx].items.length,
                        itemBuilder: (_, i) {
                          final item = sets[_stickerSetIdx].items[i];
                          return InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: () {
                              setState(() => _showStickers = false);
                              _sendChat(stickerUrl: item.url);
                            },
                            child: Image.network(
                              sameOriginCdnUrl(item.url),
                              fit: BoxFit.contain,
                              errorBuilder: (_, __, ___) => Icon(
                                  Icons.broken_image,
                                  color: yptGrey600(context)),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }

  // Emoji picker, built in, no new package: a grid of common emoji
  // that inserts the picked emoji into the message box. This is an
  // emoji picker for typing, not the reaction picker. Before this,
  // the emoji button only opened the sticker panel, so there was no
  // way to type an emoji from the composer on PC. (Ishu Kr, point 16.)
  static const List<String> _emojis = [
    '😀', '😃', '😄', '😁', '😆', '😅', '😂', '🤣',
    '😊', '😇', '🙂', '🙃', '😉', '😌', '😍', '🥰',
    '😘', '😗', '😙', '😚', '😋', '😛', '😝', '😜',
    '🤪', '🤨', '🧐', '🤓', '😎', '🥸', '🤩', '🥳',
    '😏', '😒', '😞', '😔', '😟', '😕', '🙁', '☹️',
    '😣', '😖', '😫', '😩', '🥺', '😢', '😭', '😤',
    '😡', '😠', '🤯', '😳', '🥵', '🥶', '😱', '😨',
    '😰', '😥', '😓', '🤗', '🤔', '🤭', '🤫', '🤥',
    '😶', '😐', '😑', '😬', '🙄', '😯', '😦', '😧',
    '😮', '😲', '🥱', '😴', '🤤', '😪', '😵', '🤐',
    '🤢', '🤮', '🤧', '😷', '🤒', '🤕', '🤑', '🤠',
    '❤️', '🧡', '💛', '💚', '💙', '💜', '🖤', '🤍',
    '💔', '💯', '💥', '✨', '⭐', '🌟', '🔥', '🎉',
    '👍', '👎', '👌', '🤌', '✌️', '🤞', '🤟', '🤘',
    '🤙', '👏', '🙌', '🙏', '💪', '🎊', '🎈', '🎁',
    '🐶', '🐱', '🐭', '🐹', '🐰', '🦊', '🐻', '🐼',
    '🐨', '🐯', '🦁', '🐮', '🐷', '🐸', '🐵', '🦄',
    '🌸', '🌺', '🌻', '🌞', '🌈', '☀️', '🌧', '❄️',
    '⚽', '🏀', '🏈', '⚾', '🎾', '🏐', '🏉', '🎱',
    '🏓', '🏸', '🏆', '🎮', '🎲', '🎯', '🎸', '🎵',
    '🎶', '🎧', '📚', '✏️', '📝', '💡', '🔑', '👀',
  ];

  void _insertEmoji(String emoji) {
    final ctrl = _chatCtrl;
    final sel = ctrl.selection;
    final text = ctrl.text;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final newText = text.replaceRange(start, end, emoji);
    ctrl.value = ctrl.value.copyWith(
      text: newText,
      selection: TextSelection.collapsed(offset: start + emoji.length),
    );
  }

  Widget _emojiPanel() {
    return Container(
      height: 230,
      decoration: BoxDecoration(
        color: yptCardColor(context),
        border: Border(top: BorderSide(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.1))),
      ),
      child: GridView.builder(
        padding: const EdgeInsets.all(10),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 8,
          mainAxisSpacing: 4,
          crossAxisSpacing: 4,
        ),
        itemCount: _emojis.length,
        itemBuilder: (_, i) {
          return InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => _insertEmoji(_emojis[i]),
            child: Center(
              child: Text(_emojis[i],
                  style: const TextStyle(fontSize: 24)),
            ),
          );
        },
      ),
    );
  }

  Widget _composer() {
    return Container(
      decoration: BoxDecoration(
        color: yptCardColor(context),
        border: Border(top: BorderSide(color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.1))),
      ),
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          IconButton(
            tooltip: 'Emoji',
            icon: Icon(Icons.emoji_emotions_outlined,
                color: _showEmojis ? kBrand : yptGrey400(context)),
            onPressed: () {
              setState(() {
                _showEmojis = !_showEmojis;
                if (_showEmojis) _showStickers = false;
              });
            },
          ),
          IconButton(
            tooltip: 'Stickers',
            icon: Icon(Icons.sticky_note_2_outlined,
                color: _showStickers ? kBrand : yptGrey400(context)),
            onPressed: () {
              setState(() {
                _showStickers = !_showStickers;
                if (_showStickers) _showEmojis = false;
              });
              if (_showStickers) _loadStickers();
            },
          ),
          IconButton(
            tooltip: 'Send image',
            icon: Icon(Icons.image_outlined, color: yptGrey400(context)),
            onPressed: _uploadingImage ? null : _showImageOptionsDialog,
          ),
          Expanded(
            child: TextField(
              controller: _chatCtrl,
              minLines: 1,
              maxLines: 4,
              textInputAction: TextInputAction.send,
              decoration: InputDecoration(
                hintText: 'Message...',
                hintStyle: TextStyle(color: yptGrey600(context)),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20)),
                contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14, vertical: 9),
              ),
              onSubmitted: (_) => _sendChat(text: _chatCtrl.text),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: 'Send',
            icon: const Icon(Icons.send, color: kBrand),
            onPressed: _chatSending ? null : () => _sendChat(text: _chatCtrl.text),
          ),
        ],
      ),
    );
  }

  // ── Invite tab: QR + link ────────────────────────────────────────
  String get _inviteLink {
    final payload = '?type=groupInvite&id=${widget.group.id}';
    return 'https://link.yeolpumta.com/${base64Encode(utf8.encode(payload))}';
  }

  Widget _inviteTab() {
    final link = _inviteLink;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        const Text('Invite friends',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const SizedBox(height: 16),
        Center(
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
                color: Colors.white, borderRadius: BorderRadius.circular(14)),
            child: QrImageView(
              data: link,
              version: QrVersions.auto,
              size: 190,
              backgroundColor: Colors.white,
            ),
          ),
        ),
        const SizedBox(height: 16),
        SelectableText(
          link,
          textAlign: TextAlign.center,
          style: TextStyle(color: yptGrey400(context), fontSize: 11.5),
        ),
        const SizedBox(height: 14),
        Center(
          child: FilledButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: link));
              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Invite link copied')),
              );
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('Copy link'),
          ),
        ),
        const SizedBox(height: 14),
        Text(
          'Share this link with friends you want to study with. Opening it joins them to this group. Test it once on your phone before sharing it widely.',
          textAlign: TextAlign.center,
          style: TextStyle(color: yptGrey500(context), fontSize: 12),
        ),
      ],
    );
  }
}

class _MemberTile extends StatelessWidget {
  final GroupMember member;
  final bool studying;
  final int displayMs;
  final bool isMe;
  final VoidCallback? onTap;
  const _MemberTile({
    required this.member,
    required this.studying,
    required this.displayMs,
    required this.isMe,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final m = member;
    final accent = studying ? kBrand : null;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: isMe
                ? Border.all(
                    color: studying
                        ? kBrand
                        : Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.30),
                    width: 1.2,
                  )
                : null,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                height: 36,
                child: Center(child: _avatar()),
              ),
              const SizedBox(height: 6),
              Text(
                m.nickname,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: accent ?? yptGrey300(context),
                ),
              ),
              const SizedBox(height: 3),
              Text(
                fmtMs(displayMs),
                style: TextStyle(
                  fontSize: 12.5,
                  color: accent ?? yptGrey500(context),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Doll avatar, pose by live state and today's time. Store dolls
  /// come from the studicon CDN; the default doll (no id) uses the
  /// bundled official default character, which also changes pose
  /// with study time. A failed CDN image falls back to the matching
  /// bundled character, then to the vector YPT desk. One exception,
  /// like the official app: a member studying with the YPT app open
  /// on their phone right now shows a plain phone outline instead
  /// of the doll.
  Widget _avatar() {
    if (studying && member.inApp) return _phoneIcon();
    final si = member.studiconId;
    final poseFile =
        studiconPoseFile(studying: studying, studyMs: displayMs);
    final fallback = Image.asset(
      defaultStudiconAsset(poseFile: poseFile, studying: studying),
      height: 36,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => _glyph(),
    );
    // Default doll (no store doll equipped): the official default
    // character, bundled in the app because it has no CDN image.
    // Its pose changes with study time, like the official app.
    if (si <= 0) return fallback;
    return Image.network(
      studiconUrl(si, poseFile),
      height: 36,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => fallback,
    );
  }

  /// Plain phone outline, like the official app shows for a member
  /// studying with the YPT app open on their phone.
  Widget _phoneIcon() {
    return SizedBox(
      width: 22,
      height: 36,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: 22,
            height: 36,
            decoration: BoxDecoration(
              border: Border.all(color: kBrand, width: 1.8),
              borderRadius: BorderRadius.circular(5),
            ),
          ),
          Positioned(
            top: 5,
            child: Container(
              width: 8,
              height: 2,
              decoration: BoxDecoration(
                color: kBrand,
                borderRadius: BorderRadius.circular(1),
              ),
            ),
          ),
          Positioned(
            bottom: 4,
            child: Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                border: Border.all(color: kBrand, width: 1.4),
                shape: BoxShape.circle,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _glyph() {
    return YptDeskWidget(
      studying: studying,
      hasStudied: displayMs > 0,
      width: 44,
      height: 32,
    );
  }
}
