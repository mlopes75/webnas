import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

@JS('crypto.subtle')
external _SubtleCrypto get _subtle;

extension type _SubtleCrypto(JSObject _) implements JSObject {
  external JSPromise<JSAny> importKey(
      String format,
      JSUint8Array keyData,
      JSAny algorithm,
      bool extractable,
      JSArray<JSString> keyUsages,
      );

  external JSPromise<JSAny> deriveKey(
      JSAny algorithm,
      JSAny baseKey,
      JSAny derivedKeyType,
      bool extractable,
      JSArray<JSString> keyUsages,
      );

  external JSPromise<JSArrayBuffer> encrypt(
      JSAny algorithm,
      JSAny key,
      JSUint8Array data,
      );

  external JSPromise<JSArrayBuffer> decrypt(
      JSAny algorithm,
      JSAny key,
      JSUint8Array data,
      );
}

class CryptoP2pService {
  final JSAny _aesKey;
  static final Random _rng = Random.secure();

  CryptoP2pService._(this._aesKey);

  /// Gera uma chave de sessão aleatória de 128 bits em Base64URL para o QR Code
  static String gerarChaveSessao() {
    final bytes = Uint8List.fromList(List.generate(16, (_) => _rng.nextInt(256)));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  /// Deriva a chave AES-256-GCM juntando: Chave do QR Code + PIN separado + ID da Sala
  static Future<CryptoP2pService> fromCredentials({
    required String sessionKey,
    required String pin,
    required String roomId,
  }) async {
    final segredoCombinado = '$sessionKey:${pin.trim()}';
    final secretBytes = Uint8List.fromList(utf8.encode(segredoCombinado));
    final saltBytes = Uint8List.fromList(utf8.encode('webnas-2fa-salt:$roomId'));

    final baseKey = await _subtle
        .importKey(
      'raw',
      secretBytes.toJS,
      {'name': 'PBKDF2'}.jsify()!,
      false,
      ['deriveKey'.toJS].toJS,
    )
        .toDart;

    final aesKey = await _subtle
        .deriveKey(
      {
        'name': 'PBKDF2',
        'salt': saltBytes.toJS,
        'iterations': 120000,
        'hash': 'SHA-256',
      }.jsify()!,
      baseKey,
      {'name': 'AES-GCM', 'length': 256}.jsify()!,
      false,
      ['encrypt'.toJS, 'decrypt'.toJS].toJS,
    )
        .toDart;

    return CryptoP2pService._(aesKey);
  }

  Future<String> cifrarTexto(String texto) async {
    final cifrado = await cifrarBytes(Uint8List.fromList(utf8.encode(texto)));
    return base64Encode(cifrado);
  }

  Future<String> decifrarTexto(String payloadBase64) async {
    final decifrado = await decifrarBytes(base64Decode(payloadBase64));
    return utf8.decode(decifrado);
  }

  Future<Uint8List> cifrarBytes(Uint8List dados) async {
    final iv = Uint8List.fromList(List.generate(12, (_) => _rng.nextInt(256)));
    final cipherBuf = await _subtle
        .encrypt(
      {'name': 'AES-GCM', 'iv': iv.toJS}.jsify()!,
      _aesKey,
      dados.toJS,
    )
        .toDart;

    final cipherBytes = cipherBuf.toDart.asUint8List();
    final resultado = Uint8List(12 + cipherBytes.length);
    resultado.setRange(0, 12, iv);
    resultado.setRange(12, resultado.length, cipherBytes);
    return resultado;
  }

  Future<Uint8List> decifrarBytes(Uint8List pacote) async {
    if (pacote.length < 28) {
      throw Exception('Pacote cifrado inválido');
    }
    final iv = pacote.sublist(0, 12);
    final cipherBytes = pacote.sublist(12);

    final plainBuf = await _subtle
        .decrypt(
      {'name': 'AES-GCM', 'iv': iv.toJS}.jsify()!,
      _aesKey,
      cipherBytes.toJS,
    )
        .toDart;

    return plainBuf.toDart.asUint8List();
  }
}
