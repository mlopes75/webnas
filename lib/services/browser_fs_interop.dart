import 'dart:js_interop';
import 'dart:typed_data';
import 'package:web/web.dart' as web;
import '../models/disco_item.dart';

@JS('window.showDirectoryPicker')
external JSPromise<web.FileSystemDirectoryHandle> _showDirectoryPicker([
  JSAny? options,
]);


extension type _DirHandleExt(web.FileSystemDirectoryHandle _) implements web.FileSystemDirectoryHandle {
  external JSAny values();
}

extension type _AsyncIterator(JSObject _) implements JSObject {
  external JSPromise<_IteratorResult> next();
}

extension type _IteratorResult(JSObject _) implements JSObject {
  external bool get done;
  external web.FileSystemHandle? get value;
}

class BrowserFsInterop {
  static Future<web.FileSystemDirectoryHandle> selecionarPasta() async {
    final opts = {'mode': 'readwrite'}.jsify();
    return await _showDirectoryPicker(opts).toDart;
  }


  static Future<web.FileSystemDirectoryHandle> _resolverSubpasta(
      web.FileSystemDirectoryHandle raiz,
      List<String> path,
      ) async {
    var atual = raiz;
    for (final parte in path) {
      atual = await atual.getDirectoryHandle(parte).toDart;
    }
    return atual;
  }

  static Future<List<DiscoItem>> listarItens(
      web.FileSystemDirectoryHandle raiz,
      List<String> path,
      ) async {
    final dir = await _resolverSubpasta(raiz, path);
    final iterator = _DirHandleExt(dir).values() as _AsyncIterator;
    final List<DiscoItem> itens = [];

    while (true) {
      final res = await iterator.next().toDart;
      if (res.done) break;
      final handle = res.value;
      if (handle == null) continue;

      if (handle.kind == 'directory') {
        itens.add(DiscoItem(nome: handle.name, eDiretorio: true, tamanho: 0));
      } else if (handle.kind == 'file') {
        final fileHandle = handle as web.FileSystemFileHandle;
        final file = await fileHandle.getFile().toDart;
        itens.add(DiscoItem(nome: handle.name, eDiretorio: false, tamanho: file.size));
      }
    }

    itens.sort((a, b) {
      if (a.eDiretorio != b.eDiretorio) return a.eDiretorio ? -1 : 1;
      return a.nome.toLowerCase().compareTo(b.nome.toLowerCase());
    });
    return itens;
  }

  static Future<(Uint8List, String)> lerFicheiro(
      web.FileSystemDirectoryHandle raiz,
      List<String> path,
      String nomeFicheiro,
      ) async {
    final dir = await _resolverSubpasta(raiz, path);
    final fileHandle = await dir.getFileHandle(nomeFicheiro).toDart;
    final file = await fileHandle.getFile().toDart;
    final buffer = await file.arrayBuffer().toDart;
    final mime = file.type.isEmpty ? 'application/octet-stream' : file.type;
    return (buffer.toDart.asUint8List(), mime);
  }

  static Future<void> escreverFicheiro(
      web.FileSystemDirectoryHandle raiz,
      List<String> path,
      String nomeFicheiro,
      Uint8List dados,
      ) async {
    final dir = await _resolverSubpasta(raiz, path);
    final fileHandle = await dir
        .getFileHandle(nomeFicheiro, web.FileSystemGetFileOptions(create: true))
        .toDart;
    final writable = await fileHandle.createWritable().toDart;
    await writable.write(dados.toJS).toDart;
    await writable.close().toDart;
  }

  static Future<void> criarPasta(
      web.FileSystemDirectoryHandle raiz,
      List<String> path,
      String novaPasta,
      ) async {
    final dir = await _resolverSubpasta(raiz, path);
    await dir
        .getDirectoryHandle(novaPasta, web.FileSystemGetDirectoryOptions(create: true))
        .toDart;
  }

  static Future<void> eliminarItem(
      web.FileSystemDirectoryHandle raiz,
      List<String> path,
      String nomeItem,
      ) async {
    final dir = await _resolverSubpasta(raiz, path);
    await dir
        .removeEntry(nomeItem, web.FileSystemRemoveOptions(recursive: true))
        .toDart;
  }
}
