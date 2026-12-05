import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:webnas/services/crypto_p2p_service.dart';

void main() {
  test('AES-256-GCM 2FA cifra e decifra sinalizacao e ficheiros', () async {
    final sessionKey = CryptoP2pService.gerarChaveSessao();
    final hostCrypto = await CryptoP2pService.fromCredentials(
      sessionKey: sessionKey,
      pin: '623027',
      roomId: 'nas-teste01',
    );
    final clientCrypto = await CryptoP2pService.fromCredentials(
      sessionKey: sessionKey,
      pin: '623027',
      roomId: 'nas-teste01',
    );

    const originalMsg = '{"type":"offer","sdp":"v=0..."}';
    final cifrado = await hostCrypto.cifrarTexto(originalMsg);
    final decifrado = await clientCrypto.decifrarTexto(cifrado);
    expect(decifrado, originalMsg);

    final blocoOriginal = Uint8List.fromList(List.generate(1024, (i) => i % 256));
    final blocoCifrado = await hostCrypto.cifrarBytes(blocoOriginal);
    final blocoDecifrado = await clientCrypto.decifrarBytes(blocoCifrado);
    expect(blocoDecifrado, blocoOriginal);
  });
}