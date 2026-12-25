import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

import '../models/file_item.dart';

/// Handles directory listings, path-safe downloads, and HTTP 206 video streaming.
class FileHandler {
  /// Creates a [FileHandler] serving either [rootPath] or [selectedFiles].
  FileHandler({
    String? rootPath,
    List<String> selectedFiles = const <String>[],
  })  : _rootPath = (rootPath != null && rootPath.isNotEmpty) ? rootPath : null,
        _selectedFilesMap = _buildSelectedFilesMap(selectedFiles);

  final String? _rootPath;
  final Map<String, String> _selectedFilesMap;

  static final MimeTypeResolver _mimeResolver = MimeTypeResolver()
    ..addExtension('mkv', 'video/x-matroska')
    ..addExtension('m4v', 'video/mp4')
    ..addExtension('mov', 'video/quicktime')
    ..addExtension('webm', 'video/webm')
    ..addExtension('mp4', 'video/mp4')
    ..addExtension('avi', 'video/x-msvideo')
    ..addExtension('ts', 'video/mp2t')
    ..addExtension('vtt', 'text/vtt')
    ..addExtension('srt', 'application/x-subrip');

  static final RegExp _windowsDrivePrefix = RegExp(r'^[a-zA-Z]:');
  static final RegExp _singleByteRangePattern = RegExp(r'^bytes=(\d*)-(\d*)$');

  /// `GET /api/files?path=<relativePath>`
  Future<Response> handleListFiles(Request request) async {
    final rawPath = request.url.queryParameters['path'] ?? '';

    if (_rootPath == null && _selectedFilesMap.isEmpty) {
      return Response.ok(
        jsonEncode(const <Object>[]),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    // Selected-files fallback mode (used on iOS or when user picks individual files).
    if (_rootPath == null) {
      final segments = _sanitizeRelativeSegments(rawPath);
      if (segments == null) {
        return _forbidden('Invalid path');
      }
      if (segments.isNotEmpty) {
        return _notFound('Folder not found');
      }

      final items = <FileItem>[];
      for (final entry in _selectedFilesMap.entries) {
        final file = File(entry.value);
        if (!file.existsSync()) continue;
        final stat = file.statSync();
        if (stat.type != FileSystemEntityType.file) continue;
        items.add(
          FileItem(
            name: entry.key,
            relativePath: entry.key,
            isDir: false,
            size: stat.size,
            mimeType: resolveMimeType(file.path),
          ),
        );
      }
      items.sort(_compareItems);
      return Response.ok(
        jsonEncode(items.map((e) => e.toJson()).toList()),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    final resolved = _resolveSafeDirectory(rawPath);
    if (resolved.status == _PathResolutionStatus.forbidden) {
      return _forbidden('Path traversal is not allowed');
    }
    if (resolved.status == _PathResolutionStatus.notFound ||
        resolved.directory == null) {
      return _notFound('Directory not found');
    }

    final dir = resolved.directory!;
    final prefixSegments = resolved.relativeSegments;
    final items = <FileItem>[];

    try {
      await for (final entity in dir.list(followLinks: false)) {
        final name = p.basename(entity.path);
        // Skip hidden dotfiles/dotfolders if unreadable or resolve symlink target safely.
        final linkFreeType = FileSystemEntity.typeSync(
          entity.path,
          followLinks: false,
        );
        var isDir = linkFreeType == FileSystemEntityType.directory;
        var isFile = linkFreeType == FileSystemEntityType.file;
        var size = 0;

        if (linkFreeType == FileSystemEntityType.link) {
          // Verify symlinks do not point outside the shared root.
          if (!_isEntityInsideRealRoot(entity.path)) {
            continue;
          }
          final targetType = FileSystemEntity.typeSync(entity.path);
          isDir = targetType == FileSystemEntityType.directory;
          isFile = targetType == FileSystemEntityType.file;
        }

        if (!isDir && !isFile) continue;

        if (isFile) {
          try {
            size = File(entity.path).lengthSync();
          } on FileSystemException {
            continue;
          }
        }

        final relPath = p.posix.joinAll(<String>[...prefixSegments, name]);
        items.add(
          FileItem(
            name: name,
            relativePath: relPath,
            isDir: isDir,
            size: size,
            mimeType: isDir ? null : resolveMimeType(entity.path),
          ),
        );
      }
    } on FileSystemException {
      return _forbidden('Directory is not readable');
    }

    items.sort(_compareItems);
    return Response.ok(
      jsonEncode(items.map((e) => e.toJson()).toList()),
      headers: const <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
      },
    );
  }

  /// `GET /api/download?path=<relativePath>`
  Future<Response> handleDownload(Request request) async {
    final resolved = _resolveFileForRequest(request);
    if (resolved.errorResponse != null) {
      return resolved.errorResponse!;
    }

    final file = resolved.file!;
    final fileLength = await file.length();
    final fileName = resolved.displayName!;
    final mimeType = resolveMimeType(file.path);

    return Response.ok(
      file.openRead(),
      headers: <String, String>{
        'Content-Type': mimeType,
        'Content-Length': '$fileLength',
        'Accept-Ranges': 'bytes',
        'Content-Disposition': _contentDispositionAttachment(fileName),
        'Cache-Control': 'no-store',
      },
    );
  }

  /// `GET /api/stream?path=<relativePath>` (supports `206 Partial Content` Range requests).
  Future<Response> handleStream(Request request) async {
    final resolved = _resolveFileForRequest(request);
    if (resolved.errorResponse != null) {
      return resolved.errorResponse!;
    }

    final file = resolved.file!;
    final fileLength = await file.length();
    final mimeType = resolveMimeType(file.path);
    final rangeHeader = request.headers['range'];

    if (rangeHeader == null || rangeHeader.trim().isEmpty) {
      return Response.ok(
        fileLength == 0 ? const <int>[] : file.openRead(),
        headers: <String, String>{
          'Content-Type': mimeType,
          'Content-Length': '$fileLength',
          'Accept-Ranges': 'bytes',
          'Cache-Control': 'no-store',
        },
      );
    }

    final parsedRange = _parseByteRange(rangeHeader.trim(), fileLength);
    if (parsedRange == null) {
      return Response(
        HttpStatus.requestedRangeNotSatisfiable,
        body: 'Requested Range Not Satisfiable',
        headers: <String, String>{
          'Content-Range': 'bytes */$fileLength',
          'Accept-Ranges': 'bytes',
        },
      );
    }

    final start = parsedRange.start;
    final end = parsedRange.end;
    final contentLength = end - start + 1;

    return Response(
      HttpStatus.partialContent,
      body: file.openRead(start, end + 1),
      headers: <String, String>{
        'Content-Type': mimeType,
        'Accept-Ranges': 'bytes',
        'Content-Range': 'bytes $start-$end/$fileLength',
        'Content-Length': '$contentLength',
        'Cache-Control': 'no-store',
      },
    );
  }

  /// Resolves an accurate MIME type for [filePath].
  static String resolveMimeType(String filePath) {
    return _mimeResolver.lookup(filePath) ?? 'application/octet-stream';
  }

  _ResolvedFileResult _resolveFileForRequest(Request request) {
    final rawPath = request.url.queryParameters['path'] ?? '';
    if (rawPath.trim().isEmpty) {
      return _ResolvedFileResult.error(_badRequest('Missing path parameter'));
    }

    final segments = _sanitizeRelativeSegments(rawPath);
    if (segments == null) {
      return _ResolvedFileResult.error(
        _forbidden('Path traversal is not allowed'),
      );
    }
    if (segments.isEmpty) {
      return _ResolvedFileResult.error(_badRequest('Missing file path'));
    }

    if (_rootPath == null) {
      if (segments.length != 1) {
        return _ResolvedFileResult.error(_notFound('File not found'));
      }
      final key = segments.single;
      final path = _selectedFilesMap[key];
      if (path == null) {
        return _ResolvedFileResult.error(_notFound('File not found'));
      }
      final file = File(path);
      if (!file.existsSync()) {
        return _ResolvedFileResult.error(_notFound('File not found'));
      }
      return _ResolvedFileResult.ok(file, key);
    }

    final canonicalRoot = p.canonicalize(_rootPath);
    final candidatePath = p.canonicalize(
      p.joinAll(<String>[canonicalRoot, ...segments]),
    );
    if (candidatePath != canonicalRoot &&
        !p.isWithin(canonicalRoot, candidatePath)) {
      return _ResolvedFileResult.error(
        _forbidden('Path traversal is not allowed'),
      );
    }

    final entityType = FileSystemEntity.typeSync(
      candidatePath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.notFound) {
      return _ResolvedFileResult.error(_notFound('File not found'));
    }

    if (!_isEntityInsideRealRoot(candidatePath)) {
      return _ResolvedFileResult.error(
        _forbidden('Symlink escapes shared root'),
      );
    }

    final file = File(candidatePath);
    if (FileSystemEntity.typeSync(candidatePath) != FileSystemEntityType.file) {
      return _ResolvedFileResult.error(_notFound('File not found'));
    }

    return _ResolvedFileResult.ok(file, p.basename(candidatePath));
  }

  _ResolvedDirResult _resolveSafeDirectory(String rawPath) {
    final segments = _sanitizeRelativeSegments(rawPath);
    if (segments == null) {
      return const _ResolvedDirResult(_PathResolutionStatus.forbidden);
    }

    final rootPath = _rootPath!;
    final canonicalRoot = p.canonicalize(rootPath);
    final candidatePath = segments.isEmpty
        ? canonicalRoot
        : p.canonicalize(p.joinAll(<String>[canonicalRoot, ...segments]));

    if (candidatePath != canonicalRoot &&
        !p.isWithin(canonicalRoot, candidatePath)) {
      return const _ResolvedDirResult(_PathResolutionStatus.forbidden);
    }

    final dir = Directory(candidatePath);
    if (!dir.existsSync()) {
      return const _ResolvedDirResult(_PathResolutionStatus.notFound);
    }

    if (!_isEntityInsideRealRoot(candidatePath)) {
      return const _ResolvedDirResult(_PathResolutionStatus.forbidden);
    }

    return _ResolvedDirResult(
      _PathResolutionStatus.ok,
      directory: dir,
      relativeSegments: segments,
    );
  }

  bool _isEntityInsideRealRoot(String entityPath) {
    final rootPath = _rootPath;
    if (rootPath == null) return false;
    try {
      final realRoot = Directory(rootPath).resolveSymbolicLinksSync();
      final realTarget = FileSystemEntity.isDirectorySync(entityPath)
          ? Directory(entityPath).resolveSymbolicLinksSync()
          : File(entityPath).resolveSymbolicLinksSync();
      return realTarget == realRoot || p.isWithin(realRoot, realTarget);
    } on FileSystemException {
      return false;
    }
  }

  /// Validates and splits a client-supplied relative path.
  ///
  /// Returns `null` when path traversal or absolute path syntax is detected.
  static List<String>? _sanitizeRelativeSegments(String rawPath) {
    if (rawPath.contains('\x00')) {
      return null;
    }

    final trimmed = rawPath.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '/') {
      return const <String>[];
    }

    if (trimmed.startsWith('/') ||
        trimmed.startsWith('\\') ||
        _windowsDrivePrefix.hasMatch(trimmed)) {
      return null;
    }

    final rawSegments = trimmed.split(RegExp(r'[/\\]'));
    final cleanSegments = <String>[];

    for (final segment in rawSegments) {
      if (segment.isEmpty || segment == '.') {
        continue;
      }
      if (segment == '..') {
        return null;
      }
      // Reject sneaky double-encoded dot segments such as `%2e%2e`.
      try {
        final decodedOnce = Uri.decodeComponent(segment);
        if (decodedOnce == '..' ||
            decodedOnce.contains('/') ||
            decodedOnce.contains('\\') ||
            decodedOnce.contains('\x00')) {
          return null;
        }
      } on ArgumentError {
        return null;
      }
      cleanSegments.add(segment);
    }

    return cleanSegments;
  }

  static _ByteRange? _parseByteRange(String headerValue, int totalLength) {
    if (totalLength <= 0) {
      return null;
    }
    final match = _singleByteRangePattern.firstMatch(headerValue);
    if (match == null) {
      return null;
    }

    final startStr = match.group(1)!;
    final endStr = match.group(2)!;
    if (startStr.isEmpty && endStr.isEmpty) {
      return null;
    }

    if (startStr.isEmpty) {
      // Suffix-byte-range-spec: `bytes=-N`
      final suffixLength = int.tryParse(endStr);
      if (suffixLength == null || suffixLength <= 0) {
        return null;
      }
      final start = max(0, totalLength - suffixLength);
      return _ByteRange(start, totalLength - 1);
    }

    final start = int.tryParse(startStr);
    if (start == null || start < 0 || start >= totalLength) {
      return null;
    }

    if (endStr.isEmpty) {
      return _ByteRange(start, totalLength - 1);
    }

    final requestedEnd = int.tryParse(endStr);
    if (requestedEnd == null || requestedEnd < start) {
      return null;
    }

    return _ByteRange(start, min(requestedEnd, totalLength - 1));
  }

  static Map<String, String> _buildSelectedFilesMap(List<String> files) {
    final result = <String, String>{};
    final usedNames = <String, int>{};

    for (final filePath in files) {
      if (filePath.isEmpty) continue;
      final base = p.basename(filePath);
      final count = usedNames[base] ?? 0;
      usedNames[base] = count + 1;

      final virtualName = count == 0
          ? base
          : '${p.basenameWithoutExtension(base)} (${count + 1})${p.extension(base)}';
      result[virtualName] = filePath;
    }
    return Map<String, String>.unmodifiable(result);
  }

  static int _compareItems(FileItem a, FileItem b) {
    if (a.isDir != b.isDir) {
      return a.isDir ? -1 : 1;
    }
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }

  static String _contentDispositionAttachment(String fileName) {
    final asciiFallback =
        fileName.replaceAll(RegExp(r'[^\x20-\x7E]'), '_').replaceAll('"', '_');
    final encoded = Uri.encodeComponent(fileName);
    return 'attachment; filename="$asciiFallback"; filename*=UTF-8\'\'$encoded';
  }

  static Response _forbidden(String message) => Response.forbidden(
        jsonEncode(<String, String>{'error': message}),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );

  static Response _notFound(String message) => Response.notFound(
        jsonEncode(<String, String>{'error': message}),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );

  static Response _badRequest(String message) => Response.badRequest(
        body: jsonEncode(<String, String>{'error': message}),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
}

class _ByteRange {
  const _ByteRange(this.start, this.end);
  final int start;
  final int end;
}

enum _PathResolutionStatus { ok, forbidden, notFound }

class _ResolvedDirResult {
  const _ResolvedDirResult(
    this.status, {
    this.directory,
    this.relativeSegments = const <String>[],
  });

  final _PathResolutionStatus status;
  final Directory? directory;
  final List<String> relativeSegments;
}

class _ResolvedFileResult {
  const _ResolvedFileResult.ok(this.file, this.displayName)
      : errorResponse = null;

  const _ResolvedFileResult.error(this.errorResponse)
      : file = null,
        displayName = null;

  final File? file;
  final String? displayName;
  final Response? errorResponse;
}
