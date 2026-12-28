import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_live/player/native/native_video_output.dart';

void main() {
  const Size tvBox = Size(1920, 1080);

  test('nativeVideoSurfaceSize preserves portrait 9:16 aspect ratio under all BoxFits', () {
    final contain = nativeVideoSurfaceSize(box: tvBox, videoWidth: 720, videoHeight: 1280, fit: BoxFit.contain);
    expect(contain.width, closeTo(607.5, 0.01));
    expect(contain.height, closeTo(1080.0, 0.01));

    // Cover scales proportionally to fill width without stretching; ClipRect crops height.
    final cover = nativeVideoSurfaceSize(box: tvBox, videoWidth: 720, videoHeight: 1280, fit: BoxFit.cover);
    expect(cover.width, closeTo(1920.0, 0.01));
    expect(cover.height, closeTo(3413.33, 0.05));

    // Fill intentionally stretches to full viewport.
    final fill = nativeVideoSurfaceSize(box: tvBox, videoWidth: 720, videoHeight: 1280, fit: BoxFit.fill);
    expect(fill, tvBox);

    final fitHeight = nativeVideoSurfaceSize(box: tvBox, videoWidth: 720, videoHeight: 1280, fit: BoxFit.fitHeight);
    expect(fitHeight.width, closeTo(607.5, 0.01));
    expect(fitHeight.height, closeTo(1080.0, 0.01));

    final fitWidth = nativeVideoSurfaceSize(box: tvBox, videoWidth: 720, videoHeight: 1280, fit: BoxFit.fitWidth);
    expect(fitWidth.width, closeTo(1920.0, 0.01));
    expect(fitWidth.height, closeTo(3413.33, 0.05));
  });

  test('nativeVideoSurfaceSize handles 16:9, 4:3, and 21:9 landscape streams', () {
    final uhd16x9 = nativeVideoSurfaceSize(box: tvBox, videoWidth: 2560, videoHeight: 1440, fit: BoxFit.contain);
    expect(uhd16x9.width, closeTo(1920.0, 0.01));
    expect(uhd16x9.height, closeTo(1080.0, 0.01));

    final retro4x3 = nativeVideoSurfaceSize(box: tvBox, videoWidth: 1440, videoHeight: 1080, fit: BoxFit.contain);
    expect(retro4x3.width, closeTo(1440.0, 0.01));
    expect(retro4x3.height, closeTo(1080.0, 0.01));

    final wide21x9 = nativeVideoSurfaceSize(box: tvBox, videoWidth: 2560, videoHeight: 1080, fit: BoxFit.contain);
    expect(wide21x9.width, closeTo(1920.0, 0.01));
    expect(wide21x9.height, closeTo(810.0, 0.01));
  });

  testWidgets('OverflowBox with loosened min constraints centers portrait surface under Stack.expand', (tester) async {
    tester.view.physicalSize = tvBox;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const key = ValueKey<String>('surface-box');
    final size = nativeVideoSurfaceSize(box: tvBox, videoWidth: 720, videoHeight: 1280, fit: BoxFit.contain);

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ClipRect(
              child: OverflowBox(
                alignment: Alignment.center,
                minWidth: 0,
                minHeight: 0,
                maxWidth: size.width,
                maxHeight: size.height,
                child: SizedBox.fromSize(
                  size: size,
                  child: const SizedBox.expand(key: key),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    final rect = tester.getRect(find.byKey(key));
    expect(rect.width, closeTo(607.5, 0.01));
    expect(rect.height, closeTo(1080.0, 0.01));
    expect(rect.left, closeTo(656.25, 0.01));
    expect(rect.top, closeTo(0.0, 0.01));
  });
}
