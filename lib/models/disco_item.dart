class DiscoItem {
  final String nome;
  final bool eDiretorio;
  final int tamanho;

  DiscoItem({
    required this.nome,
    required this.eDiretorio,
    required this.tamanho,
  });

  Map<String, dynamic> toMap() => {
    'nome': nome,
    'eDiretorio': eDiretorio,
    'tamanho': tamanho,
  };

  factory DiscoItem.fromMap(Map<String, dynamic> map) => DiscoItem(
    nome: map['nome'] as String,
    eDiretorio: map['eDiretorio'] as bool,
    tamanho: (map['tamanho'] as num?)?.toInt() ?? 0,
  );
}
