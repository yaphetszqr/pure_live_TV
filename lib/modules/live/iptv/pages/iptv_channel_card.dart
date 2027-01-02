import 'package:cached_network_image/cached_network_image.dart';
import 'package:pure_live/exports/exports.dart';
import 'package:pure_live/modules/live/iptv/data/database.dart' show Channel;

final _followedIptvIdsProvider = Provider<Set<String>>((ref) {
  final rooms = ref.watch(favoriteRoomControllerProvider.select((state) => state.favoriteRooms));
  return {
    for (final room in rooms)
      if (room.platform == Sites.iptvSite) room.roomId,
  };
});

class IptvChannelCard extends ConsumerWidget {
  const IptvChannelCard({
    super.key,
    required this.channel,
    required this.number,
    required this.group,
    required this.onTap,
    required this.onLongPress,
  });

  final Channel channel;
  final int number;
  final String group;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.tvTheme;
    final followed = ref.watch(_followedIptvIdsProvider.select((ids) => ids.contains(channel.id)));
    final logo = normalizeNetworkImageUrl(channel.tvgLogo);
    final label = number.toString().padLeft(3, '0');
    final fallback = FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        label,
        style: AppTextStyles.t30.copyWith(
          color: Color.lerp(theme.focusColor, theme.primaryTextColor, 0.35),
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
    return TvFocusable(
      onTap: onTap,
      onLongPress: onLongPress,
      builder: (context, focused, _) {
        final foreground = focused ? theme.onFocusedCard : theme.primaryTextColor;
        return AnimatedContainer(
          duration: TvFocusStyle.focusDuration(focused),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20.sp),
            color: focused ? theme.focusedCardColor : theme.cardColor,
            border: Border.all(color: focused ? theme.focusColor : Colors.transparent, width: 2.sp),
          ),
          padding: EdgeInsets.symmetric(horizontal: 18.w),
          child: Row(
            children: [
              Container(
                width: 86.ts(context),
                height: 72.ts(context),
                padding: EdgeInsets.all(8.sp),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14.sp),
                  color: Color.alphaBlend(theme.focusColor.withValues(alpha: 0.1), theme.backgroundColor),
                ),
                child: logo.isEmpty
                    ? fallback
                    : CachedNetworkImage(
                        imageUrl: logo,
                        cacheManager: CustomImageCacheManager.instance,
                        memCacheWidth: 200,
                        fit: BoxFit.contain,
                        placeholder: (_, _) => fallback,
                        errorWidget: (_, _, _) => fallback,
                      ),
              ),
              SizedBox(width: 18.w),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      channel.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTextStyles.t24.copyWith(color: foreground, fontWeight: FontWeight.w600),
                    ),
                    SizedBox(height: 6.h),
                    Text(
                      logo.isEmpty ? group : '$label  ·  $group',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTextStyles.t18.copyWith(color: foreground.withValues(alpha: 0.7)),
                    ),
                  ],
                ),
              ),
              if (followed) Icon(Icons.favorite_rounded, size: 22.ts(context), color: const Color(0xFFFF5C7A)),
              if (focused) Icon(Icons.play_arrow_rounded, color: foreground, size: 30.ts(context)),
            ],
          ),
        );
      },
    );
  }
}
