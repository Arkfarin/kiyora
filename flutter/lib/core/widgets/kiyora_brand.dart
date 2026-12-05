import 'package:material_ui/material_ui.dart';

import '../theme/kiyora_theme.dart';

/// Matches the Android adaptive icon and the repository's vector wordmark.
/// Painted locally so startup and shell navigation never depend on asset IO.
class KiyoraBrand extends StatelessWidget {
  const KiyoraBrand({super.key, this.size = 32, this.wordmark = true});

  final double size;
  final bool wordmark;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      RepaintBoundary(
        child: SizedBox.square(
          dimension: size,
          child: const CustomPaint(painter: _Mark()),
        ),
      ),
      if (wordmark) ...[
        const SizedBox(width: 9),
        Flexible(
          child: Text(
            'KIYORA',
            maxLines: 1,
            overflow: TextOverflow.fade,
            softWrap: false,
            style: Theme.of(context).textTheme.titleLarge
                ?.copyWith(letterSpacing: 1.5, fontWeight: FontWeight.w800),
          ),
        ),
      ],
    ],
  );
}

class _Mark extends CustomPainter {
  const _Mark();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 108, size.height / 108);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(0, 0, 108, 108),
        const Radius.circular(25),
      ),
      Paint()..color = KiyoraColors.dark.canvas,
    );
    canvas.drawLine(
      const Offset(35, 32),
      const Offset(35, 76),
      Paint()
        ..color = const Color(0xFFF1F5FF)
        ..strokeWidth = 11
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawPath(
      Path()
        ..moveTo(72, 33)
        ..lineTo(52, 52)
        ..quadraticBezierTo(48, 55, 52, 58)
        ..lineTo(72, 77),
      Paint()
        ..color = KiyoraColors.accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 11
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.drawCircle(
      const Offset(77, 27),
      4,
      Paint()..color = KiyoraColors.dark.secondary,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _Mark oldDelegate) => false;
}
