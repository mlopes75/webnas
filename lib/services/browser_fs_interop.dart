import 'dart:io';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import '../models/disco_item.dart';

class BrowserFsInterop {
  static Directory _resolverSubpasta(Directory raiz, List<String> subPath) {
    var atual = raiz;
    for (final parte in subPath) {
      atual = Directory(p.join(atual.path, parte));
    }
    return atual;
  }

  static Future<List<DiscoItem>> listarItens(
      Directory raiz,
      List<String> subPath,
      ) async {
    final dir = _resolverSubpasta(raiz, subPath);
    if (!await dir.exists()) return [];

    final List<DiscoItem> itens = [];
    await for (final entity in dir.list(followLinks: false)) {
      final nome = p.basename(entity.path);
      if (entity is Directory) {
        itens.add(DiscoItem(nome: nome, eDiretorio: true, tamanho: 0));
      } else if (entity is File) {
        final stat = await entity.stat();
        itens.add(DiscoItem(nome: nome, eDiretorio: false, tamanho: stat.size));
      }
    }

    itens.sort((a, b) {
      if (a.eDiretorio != b.eDiretorio) return a.eDiretorio ? -1 : 1;
      return a.nome.toLowerCase().compareTo(b.nome.toLowerCase());
    });
    return itens;
  }

  static Future<(Uint8List, String)> lerFicheiro(
      Directory raiz,
      List<String> subPath,
      String nomeFicheiro,
      ) async {
    final dir = _resolverSubpasta(raiz, subPath);
    final file = File(p.join(dir.path, nomeFicheiro));
    final bytes = await file.readAsBytes();
    final mime = _detectarMime(nomeFicheiro);
    return (bytes, mime);
  }

  static Future<void> escreverFicheiro(
      Directory raiz,
      List<String> subPath,
      String nomeFicheiro,
      Uint8List dados,
      ) async {
    final dir = _resolverSubpasta(raiz, subPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final file = File(p.join(dir.path, nomeFicheiro));
    await file.writeAsBytes(dados, flush: true);
  }

  static Future<void> criarPasta(
      Directory raiz,
      List<String> subPath,
      String novaPasta,
      ) async {
    final dir = _resolverSubpasta(raiz, [...subPath, novaPasta]);
    await dir.create(recursive: true);
  }

  static Future<void> eliminarItem(
      Directory raiz,
      List<String> subPath,
      String nomeItem,
      ) async {
    final dir = _resolverSubpasta(raiz, subPath);
    final alvo = p.join(dir.path, nomeItem);
    final tipo = await FileSystemEntity.type(alvo, followLinks: false);
    if (tipo == FileSystemEntityType.directory) {
      await Directory(alvo).delete(recursive: true);
    } else if (tipo != FileSystemEntityType.notFound) {
      await File(alvo).delete();
    }
  }

  static String _detectarMime(String nome) {
    final ext = p.extension(nome).toLowerCase();
    return switch (ext) {
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.png' => 'image/png',
      '.gif' => 'image/gif',
      '.webp' => 'image/webp',
      '.pdf' => 'application/pdf',
      '.txt' || '.log' || '.md' => 'text/plain; charset=utf-8',
      '.mp4' => 'video/mp4',
      '.mp3' => 'audio/mpeg',
      '.zip' => 'application/zip',
      _ => 'application/octet-stream',
    };
  }
}
