part of '../profile_details.dart';

class _NightShade extends CustomPainter {
  const _NightShade(
    this.now,
    this.longitude,
    this.latitude, {
    required this.mask,
    required this.stroke,
  });
  final Color mask;
  final Color stroke;
  final DateTime now;
  final double longitude;
  final double latitude;

  @override
  void paint(Canvas canvas, Size size) {
    const radians = math.pi / 180;
    final day = now.difference(DateTime.utc(now.year)).inDays + 1;
    final declination =
        -23.44 * radians * math.cos((day + 10) * 2 * math.pi / 365.25);
    final midnightEdge = declination >= 0 ? size.height : 0.0;
    final scale = size.width / _mapLongitudeSpan;
    final boundaryPath = Path();
    for (int i = 0; i <= 160; i++) {
      final x = size.width * i / 160;
      final lon = longitude + (x - size.width / 2) / scale;
      final angle = (15 * (now.hour + now.minute / 60 - 12) + lon) * radians;
      final boundary =
          math.atan(-math.cos(angle) / math.tan(declination)) / radians;
      final y = size.height / 2 + (latitude - boundary) * scale;
      if (i == 0) {
        boundaryPath.moveTo(x, y);
      } else {
        boundaryPath.lineTo(x, y);
      }
    }
    final night = Path.from(boundaryPath)
      ..lineTo(size.width, midnightEdge)
      ..lineTo(0, midnightEdge)
      ..close();
    canvas.drawPath(night, Paint()..color = mask);
    canvas.drawPath(
      boundaryPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = stroke,
    );
  }

  @override
  bool shouldRepaint(_NightShade old) =>
      old.now != now ||
      old.longitude != longitude ||
      old.latitude != latitude ||
      old.mask != mask ||
      old.stroke != stroke;
}

class _MapPin extends CustomClipper<Path> {
  const _MapPin();
  @override
  Path getClip(Size size) => Path()
    ..moveTo(22, 0)
    ..arcToPoint(const Offset(34, 40), radius: const Radius.circular(22))
    ..quadraticBezierTo(28, 44, 24, 50)
    ..quadraticBezierTo(22, 53, 20, 50)
    ..quadraticBezierTo(16, 44, 10, 40)
    ..arcToPoint(const Offset(22, 0), radius: const Radius.circular(22))
    ..close();
  @override
  bool shouldReclip(_MapPin oldClipper) => false;
}
