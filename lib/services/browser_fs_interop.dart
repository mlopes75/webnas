import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';
import 'package:web/web.dart' as web;
import '../models/disco_item.dart';

@JS('window.showDirectoryPicker')
external JSPromise<web.FileSystemDirectoryHandle> _showDirectoryPicker([
  JSAny? options,
]);

extension type _DirHandleExt(web.FileSystemDirectoryHandle _)
implements web.FileSystemDirectoryHandle {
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
  /// Indica se está a usar o disco virtual interno do navegador (fallback Linux)
  static bool usandoStoragePrivado = false;

  static Future<web.FileSystemDirectoryHandle> selecionarPasta() async {
    // 1. Tenta o seletor nativo de pasta (funciona no Windows/macOS ou Linux com flag)
    if (web.window.has('showDirectoryPicker')) {
      try {
        final opts = {'mode': 'readwrite'}.jsify();
        final handle = await _showDirectoryPicker(opts).toDart;
        usandoStoragePrivado = false;
        return handle;
      } catch (e) {
        // Se o erro for AbortError, o utilizador clicou em "Cancelar"
        if (e.toString().contains('AbortError')) rethrow;
        // Se for SecurityError ou NotSupportedError no Linux, cai para o fallback abaixo
      }
    }

    // 2. Fallback para Chrome no Linux / Firefox / Safari:
    // Usa o Origin Private File System (OPFS), que retorna um FileSystemDirectoryHandle
    // completo com leitura, escrita, subpastas e eliminação!
    usandoStoragePrivado = true;
    final opfsRoot = await web.window.navigator.storage.getDirectory().toDart;

    // Opcional: permite ao utilizador importar ficheiros locais para dentro deste disco virtual
    await _importarFicheirosIniciaisSeVazio(opfsRoot);

    return opfsRoot;
  }

  /// Abre o seletor padrão do Linux para o utilizador importar ficheiros para o OPFS
  static Future<int> importarFicheirosParaDisco(
      web.FileSystemDirectoryHandle destino, [
        List<String> pathAtual = const [],
      ]) async {
    final completer = Completer<List<web.File>>();
    final input = web.HTMLInputElement()
      ..type = 'file'
      ..multiple = true;

    input.onChange.listen((_) {
      final list = input.files;
      final files = <web.File>[];
      if (list != null) {
        for (int i = 0; i < list.length; i++) {
          final f = list.item(i);
          if (f != null) files.add(f);
        }
      }
      completer.complete(files);
    });

    input.click();
    final selecionados = await completer.future;

    for (final file in selecionados) {
      final buffer = await file.arrayBuffer().toDart;
      final bytes = buffer.toDart.asUint8List();
      await escreverFicheiro(destino, pathAtual, file.name, bytes);
    }

    return selecionados.length;
  }

  static Future<int> importarPastaParaDisco(
      web.FileSystemDirectoryHandle raiz, [
        List<String> pathBase = const [],
      ]) async {
    final completer = Completer<List<web.File>>();
    final input = web.HTMLInputElement()
      ..type = 'file'
      ..setAttribute('webkitdirectory', '')
      ..multiple = true;

    input.onChange.listen((_) {
      final list = input.files;
      final files = <web.File>[];
      if (list != null) {
        for (int i = 0; i < list.length; i++) {
          final f = list.item(i);
          if (f != null) files.add(f);
        }
      }
      completer.complete(files);
    });

    input.click();
    final selecionados = await completer.future;

    for (final file in selecionados) {
      final relPath = file.webkitRelativePath;
      final partes = relPath.split('/');
      final nomeFicheiro = partes.last;
      final subpastas = partes.length > 1
          ? partes.sublist(0, partes.length - 1)
          : <String>[];

      final caminhoCompleto = [...pathBase];
      for (final pasta in subpastas) {
        await criarPasta(raiz, caminhoCompleto, pasta);
        caminhoCompleto.add(pasta);
      }

      final buffer = await file.arrayBuffer().toDart;
      final bytes = buffer.toDart.asUint8List();
      await escreverFicheiro(raiz, caminhoCompleto, nomeFicheiro, bytes);
    }
    return selecionados.length;
  }

  static Future<void> exportarFicheiroDoDisco(
      web.FileSystemDirectoryHandle raiz,
      List<String> path,
      String nomeFicheiro,
      ) async {
    final (bytes, mime) = await lerFicheiro(raiz, path, nomeFicheiro);
    final blob = web.Blob(
      [bytes.toJS].toJS,
      web.BlobPropertyBag(type: mime),
    );
    final url = web.URL.createObjectURL(blob);
    final anchor = web.HTMLAnchorElement()
      ..href = url
      ..download = nomeFicheiro;
    anchor.click();
    web.URL.revokeObjectURL(url);
  }



  static Future<void> _importarFicheirosIniciaisSeVazio(
      web.FileSystemDirectoryHandle root) async {
    final itens = await listarItens(root, []);
    if (itens.isEmpty) {
      await importarFicheirosParaDisco(root);
    }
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
