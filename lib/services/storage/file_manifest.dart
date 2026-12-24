/// Content-addressed file manifest + source matching for shared storage.
/// Pure data; serialised over the mesh. No I/O here.
library;

/// Default chunk size for multi-source transfer (4 MiB, aligned).
const int kDefaultChunkSize = 4 * 1024 * 1024;

/// One chunk of a file. [sha256] may be null when not yet known.
class ChunkInfo {
  final int offset;
  final int length;
  final String? sha256;

  const ChunkInfo({required this.offset, required this.length, this.sha256});

  Map<String, dynamic> toMap() => {
        'offset': offset,
        'length': length,
        if (sha256 != null) 'sha256': sha256,
      };

  factory ChunkInfo.fromMap(Map<dynamic, dynamic> m) => ChunkInfo(
        offset: (m['offset'] as num?)?.toInt() ?? 0,
        length: (m['length'] as num?)?.toInt() ?? 0,
        sha256: m['sha256'] as String?,
      );
}

/// Split [size] into [chunkSize]-aligned chunks.
List<ChunkInfo> planChunks(int size, {int chunkSize = kDefaultChunkSize}) {
  if (size <= 0) return const [];
  final chunks = <ChunkInfo>[];
  var off = 0;
  while (off < size) {
    final len = (size - off < chunkSize) ? size - off : chunkSize;
    chunks.add(ChunkInfo(offset: off, length: len));
    off += len;
  }
  return chunks;
}

/// What kind of source a file can be pulled from.
enum SourceKind { localFile, http, peer, smb, nfs, nas, unknown }

SourceKind sourceKindFromString(String? s) => switch (s) {
      'localFile' => SourceKind.localFile,
      'http' => SourceKind.http,
      'peer' => SourceKind.peer,
      'smb' => SourceKind.smb,
      'nfs' => SourceKind.nfs,
      'nas' => SourceKind.nas,
      _ => SourceKind.unknown,
    };

/// One location holding (a copy of) a file. Two sources are *the same file*
/// only when [size] matches and, when both know it, [sha256] matches.
class SourceLocation {
  /// URI: `file:///…`, `http://peer:port/storage/read?…`, `smb://…`, `nfs://…`.
  final String uri;
  final SourceKind kind;
  final int size;
  final String? sha256; // whole-file hash if known
  final String? nodeId; // peer node id for `peer` kind
  final String? name; // display name / file name
  final double? speedGbps; // measured source→reader speed, null if unknown

  const SourceLocation({
    required this.uri,
    required this.kind,
    required this.size,
    this.sha256,
    this.nodeId,
    this.name,
    this.speedGbps,
  });

  Map<String, dynamic> toMap() => {
        'uri': uri,
        'kind': kind.name,
        'size': size,
        if (sha256 != null) 'sha256': sha256,
        if (nodeId != null) 'nodeId': nodeId,
        if (name != null) 'name': name,
        if (speedGbps != null) 'speedGbps': speedGbps,
      };

  factory SourceLocation.fromMap(Map<dynamic, dynamic> m) => SourceLocation(
        uri: (m['uri'] as String?) ?? '',
        kind: sourceKindFromString(m['kind'] as String?),
        size: (m['size'] as num?)?.toInt() ?? 0,
        sha256: m['sha256'] as String?,
        nodeId: m['nodeId'] as String?,
        name: m['name'] as String?,
        speedGbps: (m['speedGbps'] as num?)?.toDouble(),
      );
}

/// Manifest of one file: size + whole hash + per-chunk hashes.
class FileManifest {
  final String name;
  final int size;
  final String sha256; // whole-file
  final int chunkSize;
  final List<ChunkInfo> chunks;

  const FileManifest({
    required this.name,
    required this.size,
    required this.sha256,
    required this.chunkSize,
    required this.chunks,
  });

  Map<String, dynamic> toMap() => {
        'name': name,
        'size': size,
        'sha256': sha256,
        'chunkSize': chunkSize,
        'chunks': [for (final c in chunks) c.toMap()],
      };

  factory FileManifest.fromMap(Map<dynamic, dynamic> m) => FileManifest(
        name: (m['name'] as String?) ?? '',
        size: (m['size'] as num?)?.toInt() ?? 0,
        sha256: (m['sha256'] as String?) ?? '',
        chunkSize: (m['chunkSize'] as num?)?.toInt() ?? kDefaultChunkSize,
        chunks: [
          for (final c in (m['chunks'] as List? ?? const []))
            if (c is Map) ChunkInfo.fromMap(c),
        ],
      );
}

/// Filter sources to those that hold the *same* content as [reference]:
/// size matches AND (hash matches when both known). Honest matching —
/// we never assume two same-named files are identical.
List<SourceLocation> matchingSources(
    SourceLocation reference, Iterable<SourceLocation> candidates) {
  return [
    for (final c in candidates)
      if (c.size == reference.size &&
          (reference.sha256 == null ||
              c.sha256 == null ||
              c.sha256 == reference.sha256))
        c,
  ];
}

/// Group sources by content key `size:sha256` (or `size:` when hash unknown).
Map<String, List<SourceLocation>> groupByContent(Iterable<SourceLocation> srcs) {
  final map = <String, List<SourceLocation>>{};
  for (final s in srcs) {
    final key = '${s.size}:${s.sha256 ?? ''}';
    (map[key] ??= []).add(s);
  }
  return map;
}
