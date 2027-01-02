import 'package:dpad/dpad.dart';
import 'package:pure_live/exports/exports.dart';
import 'package:pure_live/modules/live/iptv/data/database.dart' as db;
import 'package:pure_live/modules/live/iptv/pages/iptv_channel_card.dart';
import 'package:pure_live/modules/live/playback/models/live_play_args.dart';

// Imports from the phone and background sync commit to these same tables.
final iptvSourcesProvider = StreamProvider.autoDispose((ref) => DbService.to.db.watchEnabledProviders());
final iptvChannelsProvider = StreamProvider.autoDispose.family<List<db.Channel>, String>(
  (ref, id) => DbService.to.db.watchVisibleChannels(id),
);

class IptvPage extends ConsumerStatefulWidget {
  const IptvPage({super.key});

  @override
  ConsumerState<IptvPage> createState() => _IptvPageState();
}

class _IptvPageState extends ConsumerState<IptvPage> {
  static const _hot = FileUtils.systemHotProviderId;
  String? _sourceId;
  bool _loadingHot = false;
  bool _hotFailed = false;

  Future<void> _loadHot() async {
    if (_loadingHot) return;
    setState(() {
      _loadingHot = true;
      _hotFailed = false;
    });
    var loaded = false;
    try {
      loaded = await AutoSyncScheduler.instance.loadHotResources();
    } catch (error) {
      debugPrint('IPTV hot source load failed: $error');
    } finally {
      if (mounted) {
        setState(() {
          _loadingHot = false;
          _hotFailed = !loaded;
        });
      }
    }
  }

  Future<void> _pickSource(Map<String, String> sources, String current) async {
    final id = await TvDialogUtils.showSelect<String>(
      context: context,
      title: i18n('iptv_choose_source'),
      selectedValue: current,
      items: [
        for (final source in sources.entries)
          TvSelectItem(
            title: source.value,
            value: source.key,
            leading: Icon(source.key == _hot ? Icons.local_fire_department_outlined : Icons.playlist_play_rounded),
          ),
      ],
    );
    if (mounted && id != null && id != current) setState(() => _sourceId = id);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.tvTheme;
    final rows = ref.watch(iptvSourcesProvider);
    final sources = {
      for (final source in rows.value ?? const <db.Provider>[])
        if (source.id != _hot) source.id: source.name,
      _hot: i18n('iptv_hot_channels'),
    };
    final id = sources.containsKey(_sourceId) ? _sourceId! : sources.keys.first;
    return Padding(
      padding: EdgeInsets.fromLTRB(24.w, 28.h, 24.w, 8.h),
      child: Column(
        children: [
          Padding(
            padding: EdgeInsets.symmetric(horizontal: 16.w),
            child: Row(
              children: [
                Icon(Icons.live_tv_rounded, color: theme.focusColor, size: 38.ts(context)),
                SizedBox(width: 14.w),
                Text(
                  'IPTV',
                  style: AppTextStyles.t34.copyWith(color: theme.primaryTextColor, fontWeight: FontWeight.w700),
                ),
                SizedBox(width: 32.w),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: TvButton(
                      title: sources[id]!,
                      icon: const Icon(Icons.expand_more_rounded),
                      iconPosition: TvIconPosition.right,
                      onTap: () => _pickSource(sources, id),
                    ),
                  ),
                ),
                SizedBox(width: 20.w),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: 404.w),
                  child: TvButton(
                    title: i18n('iptv_import_source'),
                    icon: const Icon(Icons.playlist_add_rounded),
                    onTap: () => const IptvImportRoute().push(context),
                  ),
                ),
                SizedBox(width: 20.w),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: 370.w),
                  child: TvButton(
                    title: i18n('iptv_settings'),
                    icon: const Icon(Icons.tune_rounded),
                    onTap: () => const IptvRoute().push(context),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(height: 24.h),
          Divider(height: 1, color: theme.primaryTextColor.withValues(alpha: 0.12)),
          SizedBox(height: 16.h),
          Expanded(
            child: rows.when(
              loading: _loading,
              error: (_, _) => _retry(() => ref.invalidate(iptvSourcesProvider)),
              data: (_) => ref
                  .watch(iptvChannelsProvider(id))
                  .when(
                    loading: _loading,
                    error: (_, _) => _retry(() => ref.invalidate(iptvChannelsProvider(id))),
                    data: (channels) =>
                        channels.isEmpty ? _empty(id) : _ChannelBrowser(key: ValueKey(id), channels: channels),
                  ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _loading() => Center(child: CircularProgressIndicator(color: context.tvTheme.focusColor));

  Widget _retry(VoidCallback retry) => _message(i18n('iptv_load_error'), i18n('retry'), retry);

  Widget _empty(String id) {
    if (id != _hot) {
      return _message(
        i18n('iptv_no_channels'),
        i18n('iptv_resource_list'),
        () => const IptvResourcesRoute().push(context),
      );
    }
    if (_loadingHot) return _loading();
    if (_hotFailed) return _retry(_loadHot);
    return _message(i18n('iptv_start_hint'), i18n('iptv_load_hot'), _loadHot);
  }

  Widget _message(String text, String action, VoidCallback onTap) {
    final theme = context.tvTheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.connected_tv_rounded, size: 76.ts(context), color: theme.focusColor),
          SizedBox(height: 20.h),
          Text(
            text,
            textAlign: TextAlign.center,
            style: AppTextStyles.t24.copyWith(color: theme.primaryTextColor),
          ),
          SizedBox(height: 28.h),
          TvButton(title: action, onTap: onTap, selected: true),
        ],
      ),
    );
  }
}

class _ChannelBrowser extends StatefulWidget {
  const _ChannelBrowser({super.key, required this.channels});

  final List<db.Channel> channels;

  @override
  State<_ChannelBrowser> createState() => _ChannelBrowserState();
}

class _ChannelBrowserState extends State<_ChannelBrowser> {
  final _site = IptvSite();
  late Map<String?, List<db.Channel>> _groups;
  late Map<String, int> _numbers;
  final Map<String?, List<LiveRoom>> _roomsByGroup = {};
  (String, String, String)? _roomsHeaderSignature;

  @override
  void initState() {
    super.initState();
    _indexChannels();
  }

  @override
  void didUpdateWidget(_ChannelBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.channels != oldWidget.channels) _indexChannels();
  }

  // Keep the playlist's original channel numbers when filtering a group.
  void _indexChannels() {
    _groups = {null: widget.channels};
    _numbers = {};
    _roomsByGroup.clear();
    for (final (index, channel) in widget.channels.indexed) {
      final name = channel.groupTitle?.trim() ?? '';
      (_groups[name] ??= []).add(channel);
      _numbers[channel.id] = channel.channelNumber ?? index + 1;
    }
  }

  // null means all channels. The empty string represents ungrouped channels.
  String? _group;

  String _label(String? name) => switch (name) {
    null => i18n('iptv_all_channels'),
    '' => i18n('iptv_ungrouped'),
    _ => name,
  };

  void _play(String? groupKey, List<db.Channel> channels, int index) {
    final iptvSettings = SettingsService.to.iptvState;
    final sig = (
      iptvSettings.customIptvUserAgent.trim(),
      iptvSettings.customIptvReferer.trim(),
      iptvSettings.customIptvCookie.trim(),
    );
    if (_roomsHeaderSignature != sig) {
      _roomsByGroup.clear();
      _roomsHeaderSignature = sig;
    }
    final rooms = _roomsByGroup.putIfAbsent(
      groupKey,
      () => _site.roomsFromChannels(channels),
    );
    LivePlayRoute(LivePlayArgs.fromRoom(rooms[index], playlist: rooms)).push(context);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.tvTheme;
    final current = _groups.containsKey(_group) ? _group : null;
    final channels = _groups[current]!;
    final names = _groups.keys.toList();
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    return Row(
      children: [
        SizedBox(
          width: 328.w + 56.ts(context),
          child: TvTabView(
            memoryKey: 'iptv-groups',
            verticalEdge: DpadEdgeBehavior.leave,
            horizontalEdge: DpadEdgeBehavior.leave,
            child: ListView.separated(
              primary: false,
              padding: EdgeInsets.all(16.w),
              itemCount: names.length,
              separatorBuilder: (_, _) => SizedBox(height: 10.h),
              itemBuilder: (context, index) {
                final name = names[index];
                final selected = current == name;
                return TvFocusable(
                  key: ValueKey(name),
                  onTap: () => setState(() => _group = name),
                  builder: (context, focused, _) {
                    final color = focused ? theme.onFocusColor : theme.primaryTextColor;
                    return AnimatedContainer(
                      duration: TvFocusStyle.focusDuration(focused),
                      padding: EdgeInsets.symmetric(horizontal: 20.w, vertical: 17.h),
                      decoration: BoxDecoration(
                        color: focused
                            ? theme.focusColor
                            : selected
                            ? theme.cardColor
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(18.sp),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            name == null ? Icons.grid_view_rounded : Icons.folder_outlined,
                            size: 24.ts(context),
                            color: selected && !focused ? theme.focusColor : color,
                          ),
                          SizedBox(width: 14.w),
                          Expanded(
                            child: Text(
                              _label(name),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTextStyles.t22.copyWith(
                                color: color,
                                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                              ),
                            ),
                          ),
                          SizedBox(width: 10.w),
                          Text(
                            '${_groups[name]!.length}',
                            style: AppTextStyles.t18.copyWith(color: color.withValues(alpha: 0.75)),
                          ),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
        Expanded(
          child: Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(16.w, 18.h, 16.w, 8.h),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _label(current),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTextStyles.t26.copyWith(color: theme.primaryTextColor, fontWeight: FontWeight.w600),
                      ),
                    ),
                    Expanded(
                      flex: 2,
                      child: Text(
                        i18n('iptv_remote_hint'),
                        textAlign: TextAlign.end,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTextStyles.t18.copyWith(color: theme.secondaryTextColor.withValues(alpha: 0.75)),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: TvTabView(
                  memoryKey: 'iptv-channels',
                  verticalEdge: DpadEdgeBehavior.leave,
                  horizontalEdge: DpadEdgeBehavior.leave,
                  child: GridView.builder(
                    key: ValueKey(current),
                    primary: false,
                    padding: EdgeInsets.all(16.w),
                    gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 480.ts(context) * textScale,
                      mainAxisExtent: 116.ts(context) * textScale,
                      crossAxisSpacing: 20.w,
                      mainAxisSpacing: 18.h,
                    ),
                    itemCount: channels.length,
                    itemBuilder: (context, index) {
                      final ch = channels[index];
                      return IptvChannelCard(
                        key: ValueKey(ch.id),
                        channel: ch,
                        number: _numbers[ch.id]!,
                        group: _label(ch.groupTitle?.trim() ?? ''),
                        onTap: () => _play(current, channels, index),
                        onLongPress: () => FavOperateUtil.toggleRoomFollowDialog(context, _site.roomFromChannel(ch)),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
