# Diário da bancada e dos pull requests

## 10 de dezembro de 2026

A bancada usa um Alienware m16 R2 com Core Ultra 7 155H, 16 GB de RAM e RTX 4060 Laptop de 8 GB. A referência local V2 é `532625d4`. A candidata local `914ee422` reúne quatro mudanças para um teste no perfil Series S. Esses identificadores se referem ao checkout da bancada.

| Mudança em avaliação | Origem | Resultado e próximo teste |
| --- | --- | --- |
| Preservar a última textura completa quando falha a leitura ou o upload de um mip | [LarpCity #403, de erdtreefaithful](https://github.com/larpcity/larp/pull/403) | Quatro testes D3D12 de leitura de pixels passaram na candidata. Cobrem falha de leitura, de upload, de primeira carga e de níveis herdados. A aparência do terrário ainda requer comparação em cena. |
| Dar outra chance a uma vista de textura reutilizada antes de descartá-la | [LarpCity #3438, de BeegSchmooze](https://github.com/larpcity/larp/pull/3438) | Mudança portada para a candidata. Falta medir seu efeito isolado na mesma rota. |
| Mostrar o nível de textura disponível e promovê-lo quando chegarem os dados | Porte local de Rebar `b25ca6e` | Integrado à candidata. Verificação visual prevista na chegada ao terrário, após 20 segundos e ao voltar ao local. |
| Preparar antecipadamente um pipeline observado na transição | Experimento local | A V2 registrou 3,484 s de espera em um intervalo de 3,763 s. Para atribuir uma melhora à mudança, é preciso confirmar que o mesmo pipeline ficou pronto antes do primeiro uso e que o desenho foi executado. |

**Contribuição enviada ao LarpCity.** Repetimos os quatro testes D3D12 no commit exato do PR #403, `0b5219ad`, com Rust MSVC 1.98.1 e Windows build 26300. Os quatro passaram na RTX 4060 Laptop (driver 621.47) e os quatro passaram na Intel Arc integrada (driver 32.0.101.8860). Na falha de upload, a textura anterior continuou legível e a nova foi publicada uma vez após a repetição. O resultado foi enviado como [validação de hardware no PR #403](https://github.com/larpcity/larp/pull/403#issuecomment-7593052856). A main oficial consultada estava em `a6673da4`. A medição foi feita no PR. A comparação de gameplay com essa main permanece pendente.

**Gameplay.** Na rodada `20261210-115031`, em 10 de dezembro, o jogador marcou a conversa no barco e a entrega do controle. O arquivo de campanha observado na saída permaneceu na revisão inicial `SARC0015 v2`. A rodada partiu do Prólogo. A comparação de desempenho segue planejada com o mesmo save padrão `v44`, perfil, tela e percurso.

**Save sob comando.** O protótipo de bancada passou em um teste offline de despacho e o coletor preservou uma revisão sintética de campanha. O ensaio da Casa do Jason está preparado. Falta observar uma gravação real e, depois de reiniciar, confirmar cena, objetivo e avanço da missão. Essa investigação de mod permanece no âmbito do fork.

**Como registrar contribuições.** Acrescentar ao diário o PR de origem, o autor, o commit efetivamente testado, o hardware, o resultado e o link para o comentário ou PR enviado pelo fork. Registrar também falhas ou resultados parciais. Para uma mudança própria, verificar duplicatas, reproduzir na `main` oficial e seguir o [guia de contribuição](https://github.com/larpcity/larp/blob/main/CONTRIBUTING.md), as [regras de revisão](https://github.com/larpcity/larp/blob/main/AGENTS.md) e o [modelo de PR](https://github.com/larpcity/larp/blob/main/.github/PULL_REQUEST_TEMPLATE.md).
