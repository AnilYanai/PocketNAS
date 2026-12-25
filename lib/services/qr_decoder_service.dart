import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:zxing2/qrcode.dart';

/// Pure-Dart decoder extracting QR payloads from screenshot/image bytes.
class QrDecoderService {
  /// Decodes a QR code from raw PNG/JPEG/WebP/BMP [bytes], or returns `null`.
  static String? decodeBytes(Uint8List bytes) {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;

    // Downscale huge screenshots slightly to keep decoding fast on mobile/desktop.
    final working = (decoded.width > 1600 || decoded.height > 1600)
        ? img.copyResize(
            decoded,
            width: decoded.width >= decoded.height ? 1400 : null,
            height: decoded.height > decoded.width ? 1400 : null,
          )
        : decoded;

    final pixels = _toRgbInt32(working, invert: false);
    final source = RGBLuminanceSource(working.width, working.height, pixels);

    final direct = _tryDecodeSource(source);
    if (direct != null) return direct;

    // Fallback for inverted (light-on-dark) QR screenshots.
    final invertedPixels = _toRgbInt32(working, invert: true);
    final invertedSource = RGBLuminanceSource(
      working.width,
      working.height,
      invertedPixels,
    );
    return _tryDecodeSource(invertedSource);
  }

  static String? _tryDecodeSource(LuminanceSource source) {
    final reader = QRCodeReader();
    for (final binarizer in <Binarizer>[
      HybridBinarizer(source),
      GlobalHistogramBinarizer(source),
    ]) {
      try {
        final result = reader.decode(BinaryBitmap(binarizer));
        if (result.text.isNotEmpty) {
          return result.text;
        }
      } on ReaderException {
        // Try next binarizer strategy.
      } catch (_) {
        // Ignore malformed/non-QR regions.
      }
    }
    return null;
  }

  static Int32List _toRgbInt32(img.Image image, {required bool invert}) {
    final width = image.width;
    final height = image.height;
    final pixels = Int32List(width * height);
    var index = 0;

    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final p = image.getPixel(x, y);
        final a = p.aNormalized;
        // Composite transparent pixels over white background so transparent QR PNGs decode cleanly.
        var r = (p.r * a + 255 * (1 - a)).round().clamp(0, 255);
        var g = (p.g * a + 255 * (1 - a)).round().clamp(0, 255);
        var b = (p.b * a + 255 * (1 - a)).round().clamp(0, 255);
        if (invert) {
          r = 255 - r;
          g = 255 - g;
          b = 255 - b;
        }
        pixels[index++] = (r << 16) | (g << 8) | b;
      }
    }
    return pixels;
  }
}
