# Playbook do LuciaCaminos

O [diário da bancada e dos pull requests](luciacaminos-diario.md) acompanha as revisões posteriores, os resultados na RTX 4060 Laptop e o estado das contribuições ao LarpCity.

Compile com **cargo build --release --locked -p larp**. Consulte a
[configuração do Larp](setup-and-quickstart.md) para o layout da instalação.
Os arquivos do jogo vêm da instalação local do usuário.

O perfil observado usa 3440×1440, texturas full, RT e Frame Generation
desligado. Preserve os saves e o cache. Compare a mesma rota, com PresentMon
e memória por PID e RunId. Desligue captura PNG e tempos de placa para medir
FPS. Abra o jogo manualmente.

## Evidência da revisão 1abf780

- D3D12: 30.000 operações comparadas no alocador, com os mesmos offsets e resultados.
- GPU: 418 testes passaram. HLE: 308 passaram e quatro testes de captura de mouse repetiram falhas anteriores.
- O teste do Windows confirmou a liberação de páginas após DirectStorage terminar.
- A coleta comparável do LG pertence a uma versão anterior. O aceite do trailer,
  do áudio e da meta de 25–30 FPS permanece pendente.

Os scripts em **local-windows** documentam o ambiente em **D:\Larp-Teste**.
O launcher confere o hash da build instalada. Configure os pré-requisitos
antes de executá-lo em outra máquina.
