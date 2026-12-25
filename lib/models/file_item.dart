/// Metadata for a file or subfolder exposed by the PocketNAS HTTP API.
class FileItem {
  /// Creates an immutable [FileItem] descriptor.
  const FileItem({
    required this.name,
    required this.relativePath,
    required this.isDir,
    required this.size,
    this.mimeType,
  });

  /// Creates a [FileItem] from a JSON map returned by `GET /api/files`.
  factory FileItem.fromJson(Map<String, dynamic> json) {
    return FileItem(
      name: json['name'] as String? ?? '',
      relativePath: json['relativePath'] as String? ?? '',
      isDir: json['isDir'] as bool? ?? false,
      size: (json['size'] as num?)?.toInt() ?? 0,
      mimeType: json['mimeType'] as String?,
    );
  }

  /// Display name of the file or folder.
  final String name;

  /// POSIX-style (`/`) relative path from the shared root.
  final String relativePath;

  /// Whether this entry is a directory.
  final bool isDir;

  /// File size in bytes (`0` for directories).
  final int size;

  /// Resolved MIME type for files, or `null` for directories.
  final String? mimeType;

  /// Serializes this entry for JSON API responses.
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'name': name,
      'relativePath': relativePath,
      'isDir': isDir,
      'size': size,
      'mimeType': mimeType,
    };
  }
}
