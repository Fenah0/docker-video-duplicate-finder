# VDF 4.1.1: por que o modo nativo gera amostras diferentes do modo processo

Pesquisa e medição de 10/12/2026, das 17h30 às 18h30 (GMT-3), no sestower. Fontes primárias: código
upstream do VDF v4.1.1, código-fonte do FFmpeg 8.0.3 (o mesmo tarball que `src/ffmpeg/build.sh`
compila), o mapa de bibliotecas do FFmpeg.AutoGen v8.1.0.0 e medições próprias. Caminhos `VDF.Core/...`
referem-se ao VDF 4.1.1. Caminhos `libswscale/...`, `libavfilter/...` e `fftools/...` referem-se ao
FFmpeg 8.0.3. Os arquivos de teste aparecem como `f01` a `f10` (tabela da seção 3.2).

## 1. Resposta curta

- **Causa principal: a chamada de cor do swscale.** Os dois modos usam o mesmo swscale com o mesmo
  `SWS_BICUBIC`, por entradas diferentes. O modo processo passa pelo filtro `scale` do ffmpeg. No
  FFmpeg 8.0, esse filtro chama `sws_scale_frame()`, que monta um grafo e chama
  `sws_setColorspaceDetails()` com a matriz de cor do frame de origem e a do frame de saída. A saída
  `gray` não tem matriz: vale a "não especificada", que no swscale é BT.601. O modo nativo do VDF chama
  só `sws_getContext()` e `sws_scale()`, sem essa chamada. Dois efeitos medidos:
  1. Em fonte BT.709 ou BT.2020, as matrizes diferem, e o swscale converte por um RGB intermediário de
     32×32: decodifica com BT.709 e recalcula o cinza com os pesos BT.601. O nativo só reduz o plano Y
     e expande a faixa limitada (16–235) para completa (0–255).
  2. Em fonte 4K (`f08`, BT.601), a cor também muda sem RGB intermediário. Pelo código, a redução de
     3840×2160 para 32×32 é grande demais para um filtro bicúbico, e o swscale a divide em duas etapas.
     A chamada de cor do caminho processo propaga a expansão de faixa para a primeira etapa. Isso é
     leitura de código; a medição prova só que a chamada, sozinha, reproduz os bytes.

  Com o frame fixado, só a cor já tornou diferentes 199 das 200 amostras dos 10 arquivos reais (a
  exceção é uma amostra de `f08`). A diferença média por pixel ficou entre 3,0 e 17,5 níveis, numa
  escala de 0 a 255.
- **Causa secundária: o frame escolhido.** O ffmpeg CLI soma o `start_time` do contêiner ao `-ss` e
  filtra pelo `best_effort_timestamp`. O VDF nativo compara o `pts` com a posição pura. Nos MKV/WebM
  cujo contêiner começa em −7 ms (áudio Opus), o CLI aceita um frame que começa até 7 ms antes da
  posição, e o nativo pega o seguinte. Isso mudou o frame em 20 de 80 posições desses quatro arquivos
  (15 % a 35 % por arquivo) e em nenhuma posição dos outros seis.
- **É normal?** As duas saídas são o comportamento esperado do FFmpeg para as chamadas que cada
  caminho faz. Não é bug do FFmpeg nem efeito do FFmpeg.AutoGen 8.1.0 sobre as bibliotecas 8.0.3: uma
  réplica em C, compilada com cabeçalhos 8.1.4 e rodando nas bibliotecas 8.0.3 da imagem, reproduziu
  **179 de 180** amostras do modo nativo. A que faltou veio do fallback de processo. O defeito é do
  VDF: ele trata os dois caminhos como intercambiáveis, no cache e no fallback por posição, mas eles
  não geram os mesmos bytes com o FFmpeg 8.0. O fallback chega a misturar os dois caminhos dentro de
  uma mesma entrada (seção 4.5). Das duas saídas, a do nativo é a mais fiel ao luma da fonte. A do
  processo aplica pesos BT.601 a fontes BT.709, e o próprio swscale admite isso num comentário
  (`libswscale/graph.c:497-502`).
- **Impacto na detecção.** Com as configurações de produção (`Percent` 99, gray e pHash combinados,
  `IgnoreBlackPixels`), um vídeo amostrado nos dois modos **não casa consigo mesmo pelo cinza em
  nenhum dos 10 arquivos**: a diferença média ficou entre 1,21 % e 6,93 %, para um limite de 1 %. Pelo
  pHash, que a 99 % exige hashes idênticos em pelo menos 12 das 20 posições, casou em 4 de 9 arquivos.
  No modo combinado, portanto, só 4 de 9 casaram consigo mesmos (seção 4.4). Isso vale para qualquer
  banco que misture os dois modos. Não medi se um banco feito só no modo nativo forma os mesmos grupos
  que um feito só no modo processo (seção 6).
- **Defeito à parte no modo nativo: perda de cobertura.** O timeout nativo de 15 s por posição dispara
  sob carga. Se o log capturado do FFmpeg contém "partial file" ou "Could not find codec parameters",
  o VDF classifica a falha como arquivo corrompido. O primeiro aparece na própria leitura interrompida
  pelo timeout. O segundo é um aviso inofensivo da capa PNG de MP4s. Com isso, o VDF não tenta o modo
  processo e marca o arquivo com `ThumbnailError`. Na primeira rodada nativa isso tirou 1 dos 10
  arquivos do scan. Na segunda, tirou 3. O modo processo amostrou os três sem erro (seção 4.5).
- **O que torna o modo nativo idêntico ao modo processo.** Duas mudanças no VDF, nenhuma no FFmpeg.
  Ambas foram verificadas byte a byte:
  1. **Cor.** Converter o `AVFrame` decodificado com `sws_scale_frame()`, preservando as etiquetas de
     cor dele, para um frame `GRAY8` 32×32 marcado como faixa completa. É o que o filtro `scale` faz.
  2. **Tempo.** Somar `AVFormatContext.start_time` ao alvo e comparar o `best_effort_timestamp`.

  A réplica com as duas mudanças reproduziu **200 de 200** amostras do modo processo, nos 10 arquivos.
  Uma alternativa reproduziu 23 de 23 amostras testadas: manter `sws_getContext()` e acrescentar a
  mesma chamada `sws_setColorspaceDetails()` que o grafo faz. Ela depende de detalhes internos do
  FFmpeg 8.0, então a primeira é mais segura. Para adotar o modo nativo, também seria preciso corrigir
  o timeout e a classificação de erro do item anterior.

## 2. Os dois caminhos no código

### 2.1 Modo processo

- Argumentos: `-ss <posição> -i <arquivo> -vf scale=32:32:flags=bicubic,format=gray -f rawvideo
  -pix_fmt gray -frames:v 1 pipe:1` (`VDF.Core/FFTools/FfmpegEngine.cs:653-657, 701-743`). A posição é
  um `TimeSpan` formatado (`FfmpegEngine.cs:717`).
- O ffmpeg soma o `start_time` do contêiner ao alvo (`fftools/ffmpeg_demux.c:1923-1926`) e busca o
  ponto anterior (`ffmpeg_demux.c:1929-1945`). Depois descarta, pelo filtro `trim`, os frames com
  `pts` menor que o alvo (`ffmpeg_demux.c:1956, 1104-1105`; `libavfilter/trim.c:96-103`). O `pts` que
  chega ao filtro é o `best_effort_timestamp` (`fftools/ffmpeg_dec.c:403`).
- O filtro `scale` cria o contexto com `sws_alloc_context()` (`libavfilter/vf_scale.c:314`), aplica
  `flags=bicubic` (`vf_scale.c:409-412`) e converte com `sws_scale_frame()` (`vf_scale.c:879`). Como
  esse contexto nunca passou por `sws_init_context()`, o `sws_scale_frame()` não usa a API legada:
  monta um grafo (`libswscale/swscale.c:1368-1391, 1444-1474`).
- O libavfilter marca a ligação `gray` com faixa completa e matriz `unspecified`, porque cinza não é
  YUV "regular" para ele (`libavfilter/avfiltergraph.c:716-726, 791-803`). O swscale faz o mesmo ao ler
  o frame de saída (`libswscale/format.c:328-334`). Com `-loglevel verbose`, o filtro registrou
  `yuv420p csp:bt709 range:tv -> fmt:gray csp:unknown range:pc flags:0x00000004`.
- Para saída cinza, o grafo copia as primárias e a transferência da origem, para não acionar o
  mapeamento de gamut (`libswscale/graph.c:497-507`). A passagem de escala é criada com
  `sws_init_context()` e logo depois recebe `sws_setColorspaceDetails()` com as matrizes
  `sws_getCoefficients(src.csp)` e `sws_getCoefficients(dst.csp)` e as faixas dos frames
  (`graph.c:393-457`). A matriz não especificada é a tabela BT.601 (`libswscale/yuv2rgb.c:47-66`).
- Se as matrizes diferem entre YUV e cinza, o swscale monta uma cascata por RGB e registra "YUV color
  matrix differs for YUV->YUV, using intermediate RGB to convert" (`libswscale/utils.c:906-967`). Essa
  linha apareceu com `-loglevel debug` no arquivo BT.709 e não apareceu no arquivo BT.601.
- Quando o filtro de redução fica grande demais, o swscale divide a escala em duas etapas
  (`utils.c:488-491, 1824-1851`). Uma chamada posterior a `sws_setColorspaceDetails()` é repassada à
  etapa principal da cascata com as faixas pedidas (`utils.c:904-905`).

### 2.2 Modo nativo

- O arquivo é aberto uma vez, e o decodificador e o contexto swscale servem às 20 posições
  (`FfmpegEngine.cs:302-402`). Para cada posição, o VDF faz `av_seek_frame(..., AVSEEK_FLAG_BACKWARD)` e
  decodifica até `pts >= alvo`. O alvo é a posição × base de tempo do stream, **sem** `start_time`
  (`VDF.Core/FFTools/FFmpegNative/VideoStreamDecoder.cs:176-190, 266-267`).
- A conversão vai direto do formato do frame para `GRAY8` 32×32 com `SWS_BICUBIC`
  (`FfmpegEngine.cs:345-350`; `FFmpegNative/VideoFrameConverter.cs:42-65`), seguida de `sws_scale()`
  (`VideoFrameConverter.cs:104-116`). Nenhuma etiqueta de cor do frame é usada.
- O `sws_getContext()` inicializa as duas matrizes com a mesma tabela padrão (`libswscale/utils.c:1142-1146`)
  e marca o cinza como faixa completa (`utils.c:768-804, 1924-1925`). A fonte `yuv420p` fica em faixa
  limitada, então a única transformação além da redução é a expansão de faixa do luma
  (`libswscale/swscale.c:624-645`). A réplica imprimiu `src_range=0 dst_range=1`.
- A orientação é aplicada pelo próprio VDF depois da conversão (`FfmpegEngine.cs:360-363`).

## 3. Método

### 3.1 Ambiente e braços

- **Imagem.** A de produção, `localhost:5000/docker-video-duplicate-finder:latest`, com FFmpeg 8.0.3
  (`libavcodec.so.62`, `libavformat.so.62`, `libavutil.so.60`, `libswscale.so.9`) e o wrapper
  `-threads 1 -filter_threads 1` no PATH. O `vdf-cli` v4.1.1 já compilado no sestower foi montado
  somente leitura. Todo contêiner rodou com `--cpuset-cpus 16-31,48-63 --cpu-shares 256`, num host com
  load average entre 64 e 69.
- **Bancos.** Um por braço: **P** (modo processo) e **N1** e **N2** (modo nativo, duas vezes). Todos com
  `--parallelism 2 --percent 99 --use-phash --combined-matching` e o `settings.json` da evidência
  anterior (`evidence/native-binding-20261210/settings.json`), exportados com `vdf-cli db export`. Desta
  vez o log do VDF foi preservado, montando `XDG_STATE_HOME` no banco. Na rodada anterior, ele ia para
  `~/.local/state/VDF/log.txt` dentro do contêiner e se perdia com `--rm` (`VDF.Core/Utils/Logger.cs:39-42`,
  `VDF.Core/Utils/CoreUtils.cs:84-98`).
- **Réplica `vdfgrab.c`.** Programa C que repete o caminho nativo do VDF, chamada por chamada: abre o
  arquivo uma vez, busca com `AVSEEK_FLAG_BACKWARD`, decodifica até `pts >= alvo` e converte com
  `sws_getContext(..., GRAY8, SWS_BICUBIC)`. Opções que trocam um fator por vez: `-s` soma o
  `start_time`; `-b` compara o `best_effort_timestamp`; `-r frame` converte com `sws_scale_frame()`,
  como o filtro `scale`; `-r setcs` mantém `sws_getContext()` e acrescenta a chamada
  `sws_setColorspaceDetails()` que `graph.c:437-454` faz. Foi compilada num Alpine 3.24 descartável com
  `ffmpeg-dev` 8.1.4. Rodou dentro da imagem de produção, contra as bibliotecas 8.0.3 dela (o `ldd`
  confirmou).
- **Variantes.** Cada arquivo foi recalculado nas mesmas 20 posições que o VDF gravou (chaves do banco
  P):

| Variante | Cor | Tempo | Deve reproduzir |
| --- | --- | --- | --- |
| R-vdf | `sws_getContext` (nativo) | nativo | N1 |
| R-vdf-cli-ts | `sws_getContext` | CLI (`+start_time`, `best_effort`) | — |
| R-graph | `sws_scale_frame` (filtro `scale`) | nativo | — |
| R-graph-cli-ts | `sws_scale_frame` | CLI | P |
| C-bt601 | ffmpeg CLI com `scale=32:32:flags=bicubic:in_color_matrix=bt601` | CLI | R-vdf-cli-ts |
| C-default | ffmpeg CLI com os argumentos do VDF (só `f01`) | CLI | P |

- **Clipes sintéticos.** Clipes de 320×240 com rampa de luma e crominância neutra, "quente" ou "fria",
  etiquetados como BT.709 ou SMPTE 170M, passaram pelos dois caminhos.
- **Comparação.** O script `analyze.py` usa a mesma aritmética do VDF: `ScanEngine.TryCompareGrayVideos`
  (`VDF.Core/ScanEngine.cs:1632-1647`), `GrayBytesUtils.PercentageDifferenceWithoutSpecificPixels`
  (`VDF.Core/Utils/GrayBytesUtils.cs:37-39, 72-153`), `ScanEngine.TryComparePHashes`
  (`ScanEngine.cs:1585-1630`), `PHashCompare.IsDuplicateByPercent` (`VDF.Core/pHash/PHashCompare.cs:39-46`)
  e o OU do modo combinado (`ScanEngine.cs:1561-1577`).

### 3.2 Arquivos de teste

Dez vídeos da biblioteca, cada um montado sozinho e somente leitura. Aparecem identificados só por
formato.

| Id | Codec | Resolução | fps | Duração | Contêiner (`start_time`) | Cor | Disco |
| --- | --- | --- | --- | --- | --- | --- | --- |
| f01 | H.264 | 1920×1080 | 29,97 | 730 s | MKV (−0,007 s) | BT.709 | disk1 |
| f02 | H.264 | 1920×1080 | 23,976 | 642 s | MKV (−0,007 s; vídeo em +0,035 s) | BT.709 | disk2 |
| f03 | VP9 | 1920×1080 | 50 | 736 s | WebM (−0,007 s) | BT.709 | disk2 |
| f04 | H.264 | 1280×720 | 30 | 811 s | MKV (−0,007 s) | BT.709 | disk5 |
| f05 | H.264 | 1920×1080 | 59,94 | 162 s | MP4 (0) | BT.709 | disk5 |
| f06 | VP9 | 1920×1080 | 59,94 | 262 s | MKV (0) | BT.709 | disk8 |
| f07 | VP9 | 1080×1920 | 24 | 27 s | MP4 (0) | BT.709 | disk13 |
| f08 | AV1 | 3840×2160 | 60 | 101 s | MP4 (0) | SMPTE 170M (BT.601) | disk13 |
| f09 | AV1 10 bits | 720×1280 | 60 | 14 s | MP4 (0) | BT.2020, HLG | disk13 |
| f10 | AV1 | 1080×1920 | 29,97 | 53 s | MP4 (0) | BT.709 | disk17 |

Todos têm faixa limitada (`tv`), SAR 1:1 ou ausente e nenhuma matriz de rotação.

## 4. Resultados

### 4.1 Medida decisiva: quais variantes reproduzem cada banco

Amostras idênticas byte a byte, somadas nos 10 arquivos:

| Variante | = P (processo) | = N1 (nativo) |
| --- | --- | --- |
| R-vdf | 1/200 | **179/180** |
| R-vdf-cli-ts | 1/200 | 159/180 |
| R-graph | 180/200 | 1/180 |
| R-graph-cli-ts | **200/200** | 1/180 |
| C-default (`f01`) | 20/20 | 0/20 |
| C-bt601 | 20/200 | 159/180 |

- A réplica do nativo reproduz o banco nativo. A única amostra de N1 que ela não reproduz (`f06`) é
  justamente a que o VDF tirou pelo processo, depois de um timeout nativo. Essa amostra é igual a P.
- Trocar só a cor e o tempo (R-graph-cli-ts) reproduz o modo processo em 100 % das amostras.
- O teste `-r setcs` com o tempo do CLI também reproduziu P: 20/20 em `f10` (BT.709) e 3/3 em `f08`
  (4K BT.601). A diferença de cor está inteira na chamada `sws_setColorspaceDetails()`.
- O CLI com `in_color_matrix=bt601` reproduz a cor do nativo (R-vdf-cli-ts) em 181 de 200 amostras.
  Acerta 20/20 em todos os arquivos menos `f08`, onde acerta 1/20: em 4K, a etapa extra de faixa
  continua no CLI.

### 4.2 Efeito isolado de cada fator

Comparação entre variantes da réplica, sempre no mesmo frame ou no mesmo caminho de cor:

| Arquivo | Cor: amostras iguais | Cor: média de \|d\| | Cor: média (nativo − processo) | Tempo: frames diferentes |
| --- | --- | --- | --- | --- |
| f01 | 0/20 | 4,15 | +4,13 | 3/20 |
| f02 | 0/20 | 9,00 | +8,86 | 7/20 |
| f03 | 0/20 | 2,99 | +2,88 | 7/20 |
| f04 | 0/20 | 3,01 | +0,39 | 3/20 |
| f05 | 0/20 | 9,75 | +9,74 | 0/20 |
| f06 | 0/20 | 10,00 | +9,98 | 0/20 |
| f07 | 0/20 | 17,47 | +17,32 | 0/20 |
| f08 | 1/20 | 6,40 | −2,30 | 0/20 |
| f09 | 0/20 | 12,31 | +12,31 | 0/20 |
| f10 | 0/20 | 16,50 | +16,50 | 0/20 |

- Valores por pixel, de 0 a 255, em média sobre as 20 amostras. Nas fontes BT.709 e BT.2020, o modo
  processo sai mais escuro que o nativo. Em `f08`, o sinal varia por amostra (de +2,9 a −10,2 nas
  nove primeiras). É o padrão de uma expansão de faixa a mais, que escurece os tons escuros e clareia
  os claros.
- O tempo só mudou o frame nos quatro arquivos cujo contêiner começa em −7 ms. Quando mudou, a
  diferença média foi pequena, de 0,27 a 1,76 nível por pixel, porque o frame vizinho é quase igual.
- Clipes sintéticos de 320×240: com etiqueta SMPTE 170M, os dois caminhos deram bytes idênticos nas
  três crominâncias. Com etiqueta BT.709, o filtro `scale` deu bytes iguais à variante
  `sws_scale_frame` e diferentes do nativo. A diferença média (processo − nativo) foi de −2,81 na
  rampa neutra, +3,37 na quente e −3,89 na fria.

### 4.3 Determinismo do modo nativo

- Nas posições que as duas rodadas nativas decodificaram pelo caminho nativo, N1 e N2 deram bytes
  iguais: 20/20 em `f01`, `f02`, `f03`, `f04`, `f07` e `f10`, e 8/8 e 6/6 nas amostras parciais de
  `f05` e `f09`.
- Em `f06`, N1 e N2 diferem em 3 de 20 amostras. Nas duas rodadas, o timeout nativo jogou algumas
  posições para o fallback de processo, e cada rodada jogou posições diferentes. Uma entrada assim
  mistura os dois caminhos de cor, e a mistura muda a cada scan.

### 4.4 Um vídeo amostrado nos dois modos casa consigo mesmo?

Regra do VDF a `Percent` 99, conferida no código:

- **Cinza.** Para cada amostra, soma de \|d\| dos pixels em que nenhum dos dois lados é ≤ 0x20, dividida
  pelo número desses pixels e por 256 (`GrayBytesUtils.cs:37-39, 72-153`). A soma sobre as 20 amostras
  precisa ficar ≤ (1 − 0,99) × 20, ou seja média ≤ 1 % por amostra (`ScanEngine.cs:1635-1645`).
- **pHash.** Cada amostra passa se a distância de Hamming for ≤ ⌊0,01 × 64⌋ = 0 bit
  (`PHashCompare.cs:39-46`). O par casa com pelo menos ⌈0,6 × 20⌉ = 12 amostras aprovadas
  (`ScanEngine.cs:1600-1626`, `PHashRequiredMatchingSampleRatio`).
- **Combinado.** O par é duplicata se o cinza **ou** o pHash casar (`ScanEngine.cs:1561-1577`).

P contra N1, por arquivo:

| Arquivo | Amostras idênticas | pHashes idênticos | Média de \|d\| (máx.) | Cinza (limite 1 %) | pHash (≥ 12) | Combinado |
| --- | --- | --- | --- | --- | --- | --- |
| f01 | 0/20 | 1 | 4,21 (7,48) | 3,84 % ✗ | ✗ | ✗ |
| f02 | 0/20 | 12 | 9,23 (12,41) | 3,58 % ✗ | ✓ | ✓ |
| f03 | 0/20 | 2 | 3,00 (3,27) | 3,52 % ✗ | ✗ | ✗ |
| f04 | 0/20 | 6 | 3,15 (5,71) | 1,21 % ✗ | ✗ | ✗ |
| f05 | 0/20 | 15 | 9,75 (10,91) | 4,04 % ✗ | ✓ | ✓ |
| f06 | 1/20 | 14 | 9,49 (10,16) | 3,74 % ✗ | ✓ | ✓ |
| f07 | 0/20 | 9 | 17,47 (17,90) | 6,93 % ✗ | ✗ | ✗ |
| f08 | — | — | 6,40 | 2,83 % ✗ | não avaliado | — |
| f09 | 0/20 | 13 | 12,31 (13,56) | 4,86 % ✗ | ✓ | ✓ |
| f10 | 0/20 | 6 | 16,50 (17,22) | 6,84 % ✗ | ✗ | ✗ |

- `f08` não tem amostras em N1 (seção 4.5). A linha usa as amostras da réplica R-vdf, que é o que o
  nativo teria gravado. O pHash não foi recalculado fora do VDF.
- Total: 1 de 180 amostras idênticas e 78 de 180 pHashes idênticos.
- Confere com a rodada anterior de 43 arquivos (média de 6,38 a 8,99 níveis, ≈ 2,5 % a 3,5 %), que
  mostrou 0/35 arquivos idênticos.
- O pHash resiste melhor porque compara cada coeficiente com a mediana dos 64 coeficientes de baixa
  frequência (`VDF.Core/pHash/PerceptualHash.cs:23-24, 46-66`). Uma mudança suave de tom preserva boa
  parte dessa ordem. Mesmo assim, a regra de 0 bit a 99 % reprova mais da metade dos arquivos.
- Consequência prática: ligar o modo nativo num banco feito em modo processo não refaz as entradas já
  amostradas (`FfmpegEngine.cs:1011-1021`). Daí em diante, cópias novas de vídeos antigos seriam
  comparadas entre modos, e a maioria não casaria a 99 %.

### 4.5 Cobertura: arquivos perdidos no modo nativo

| Braço | Arquivo | Amostras | Texto capturado do FFmpeg | Classificação e efeito |
| --- | --- | --- | --- | --- |
| N1 | f08 (AV1 4K) | 0/20 | `stream 0, timescale not set \| Could not find codec parameters for stream 2 (Video: png, none)` | corrompido → `ThumbnailError`, sem fallback |
| N1 | f06 (VP9 MKV) | 20/20 | `Read error at pos. …` | desconhecida → fallback de processo em 1 posição |
| N2 | f05 (H.264 MP4) | 8/20 | `Packet corrupt (stream = 1, …) \| stream 0, offset …: partial file` | corrompido → `ThumbnailError`, sem fallback |
| N2 | f08 | 0/20 | igual a N1 | corrompido → `ThumbnailError`, sem fallback |
| N2 | f09 (AV1 10 bits) | 6/20 | igual a f08 | corrompido → `ThumbnailError`, sem fallback |
| N2 | f06 | 20/20 | `Read error at pos. …` | desconhecida → fallback de processo em várias posições |

- Toda falha começou com `Immediate exit requested`, ou seja `AVERROR_EXIT`. É o callback de interrupção
  do `VideoStreamDecoder`, que dispara 15 s depois do início de cada posição
  (`VideoStreamDecoder.cs:32, 45-48, 172`). O VDF constrói o decodificador nativo sem passar timeout
  (`FfmpegEngine.cs:314`). O patch de timeout desta imagem só altera o modo processo.
- A categoria é decidida por substrings no texto da exceção somado às últimas 8 linhas de aviso ou
  erro do FFmpeg capturadas na thread (`FfmpegEngine.cs:390-399`; `FFmpegNative/FfmpegLogCapture.cs`).
  "could not find codec parameters" e "partial file" estão na lista de arquivo corrompido
  (`VDF.Core/FFTools/FfmpegErrorClassifier.cs:78-89`). O aviso da capa PNG é emitido na abertura de
  muitos MP4. O "partial file" vem da própria leitura interrompida.
- Com categoria "corrompido" e decodificação por software, o VDF não tenta o processo. Ele grava
  `ThumbnailError` e mantém só as amostras já extraídas (`FfmpegEngine.cs:1037-1049, 413-415`). O
  arquivo fica fora deste scan e dos seguintes enquanto `AlwaysRetryFailedSampling=false`. No braço P,
  os três arquivos foram amostrados sem erro.
- O fenômeno depende da carga: N1 perdeu 1 arquivo e N2 perdeu 3. Isso explica o padrão da rodada
  anterior (8 entradas incompletas no nativo contra 3 no processo, "sem erro no log"): o log existia,
  mas ficou no contêiner removido. Para aqueles 43 arquivos, é inferência.

## 5. Hipóteses descartadas

- **Flags do swscale diferentes.** Os dois caminhos usam só `SWS_BICUBIC` (log do filtro:
  `flags:0x00000004`; `VideoFrameConverter.cs:42-50`). A diferença está na chamada de cor, não no
  kernel de escala.
- **ABI do FFmpeg.AutoGen 8.1.0 sobre as bibliotecas 8.0.3.** O mapa do AutoGen v8.1.0.0 pede avcodec
  62, avformat 62, avutil 60 e swscale 9 (`FFmpeg.AutoGen/generated/ffmpeg.libraries.g.cs:9-15`), os
  mesmos majors da imagem. A réplica, compilada com cabeçalhos 8.1.4 e rodando sobre as bibliotecas
  8.0.3, reproduziu todas as amostras que o VDF tirou pelo caminho nativo.
- **Decodificador nativo não determinístico.** Descartada pela seção 4.3.
- **Rotação e SAR.** Nenhum arquivo de teste tem matriz de rotação, e a saída quadrada de 32×32 apaga
  o SAR. Os bytes foram reproduzidos sem tratar nenhum dos dois. O código cobre a rotação nos dois
  caminhos: o VDF gira o resultado no nativo (`FfmpegEngine.cs:360-363`) e o ffmpeg insere `transpose`
  no CLI. Isso não foi exercitado (seção 6).
- **Threads.** O nativo decodifica com 1 thread (a réplica imprimiu `threads=1`), e o processo usa o
  wrapper de 1 thread. O controle anterior já tinha mostrado que o número de threads não muda os bytes.

## 6. O que fica sem prova

- **Grupos de duplicatas em bancos de um modo só.** Não medi se um banco feito só no modo nativo
  encontra os mesmos grupos a 99 % que um feito só no modo processo. Os 10 arquivos não têm
  duplicatas entre si, e um teste útil precisaria de pares reais. As duas cópias de um par sofrem a
  mesma transformação de cor quando têm a mesma matriz e resolução. Por isso, o efeito dentro de um
  banco puro deve ser menor que o efeito entre modos. Isso é inferência. Pares com matrizes ou
  resoluções diferentes (por exemplo 4K contra 1080p) podem divergir mais.
- **A etapa extra de faixa em 4K.** A medição mostra que a chamada `sws_setColorspaceDetails()` explica
  todos os bytes de `f08`. A descrição do mecanismo, cascata de duas etapas com a faixa repassada à
  primeira (`utils.c:488-491, 904-905, 1824-1851`), vem da leitura do código e não foi instrumentada.
  Também não medi a partir de que resolução a cascata começa.
- **Por que o RGB intermediário desloca até a rampa neutra** (−2,81 níveis no sintético BT.709). O
  efeito foi medido, mas não localizei o arredondamento responsável.
- **Fontes rotacionadas, anamórficas e decodificação por hardware.** Nenhuma no teste. A receita da
  seção 1 também não foi testada com quadros de hardware, nem no conversor RGB 224×224 da IA, que usa
  o mesmo `VideoFrameConverter`.
- **Posição do croma.** O filtro `scale` zera a posição de croma de entrada quando a opção não é dada
  (`vf_scale.c:828`). A réplica manteve a do decodificador e mesmo assim bateu 200/200. Pode importar
  em fontes com outra posição de croma.
- **Outras versões do FFmpeg.** O modo processo depende do caminho `sws_scale_frame()` do filtro `scale`.
  Não li versões anteriores à 8.0. Uma atualização do FFmpeg da imagem pode mudar também as amostras do
  modo processo e, com elas, o banco de produção. Antes de atualizar, vale repetir o controle de bytes
  idênticos.
- **Os 5 arquivos incompletos da rodada anterior.** Não foram rediagnosticados. A seção 4.5 dá o
  mecanismo provável.

## 7. Fontes

Código upstream VDF v4.1.1 (tarball da tag): `VDF.Core/FFTools/FfmpegEngine.cs` (40, 62-118, 302-402,
404-416, 490-623, 640-743, 1007-1116), `VDF.Core/FFTools/FFmpegNative/VideoStreamDecoder.cs` (32-99,
170-292), `.../VideoFrameConverter.cs` (35-117), `.../FfmpegLogCapture.cs`, `.../FFmpegHelper.cs`
(37-41), `VDF.Core/FFTools/FfmpegErrorClassifier.cs` (50-104), `VDF.Core/ScanEngine.cs` (1545-1647,
1706-1712), `VDF.Core/Utils/GrayBytesUtils.cs` (37-39, 72-191), `VDF.Core/pHash/PHashCompare.cs`
(39-46), `VDF.Core/pHash/PerceptualHash.cs` (23-67), `VDF.Core/FileEntry.cs` (171-178),
`VDF.Core/Utils/Logger.cs` (36-63), `VDF.Core/Utils/CoreUtils.cs` (73-98), `VDF.Core/VDF.Core.csproj:19`.

FFmpeg 8.0.3 (tarball oficial `ffmpeg-8.0.3.tar.xz`): `libswscale/utils.c` (480-491, 768-804, 839-842,
845-1000, 1142-1146, 1720-1742, 1824-1851, 1914-1958), `libswscale/swscale.c` (590-645, 1368-1391,
1444-1474), `libswscale/graph.c` (283-338, 393-457, 488-587), `libswscale/format.c` (293-335),
`libswscale/yuv2rgb.c` (47-66), `libavfilter/vf_scale.c` (314, 409-412, 497-520, 820-840, 879),
`libavfilter/avfiltergraph.c` (716-741, 780-826), `libavfilter/trim.c` (96-103),
`fftools/ffmpeg_demux.c` (1100-1105, 1923-1957), `fftools/ffmpeg_dec.c:403`.

FFmpeg.AutoGen v8.1.0.0: `FFmpeg.AutoGen/generated/ffmpeg.libraries.g.cs:7-16` e
`FFmpeg/include/libavutil/ffversion.h` (`8.1`).

Documentação oficial do FFmpeg: [ffmpeg.html, -ss](https://ffmpeg.org/ffmpeg.html#Main-options),
[ffmpeg-filters.html, scale (`in_color_matrix`, `out_range`)](https://ffmpeg.org/ffmpeg-filters.html#scale),
[ffmpeg-scaler.html, opções do swscale](https://ffmpeg.org/ffmpeg-scaler.html#scaler_005foptions).

Este repositório: `src/vdf/build.sh`, `src/ffmpeg/build.sh`, `rootfs/usr/local/bin/ffmpeg`,
`Dockerfile:14, 100-103`, `.scratch/vdf-performance-and-ai/research-scan-compare.md` (2.2, 2.3, 2.7) e
`evidence/native-binding-20261210/`.

Medições: sestower, 10/12/2026, das 17h30 às 18h30 (GMT-3). Os scripts (`run-vdf.sh`,
`grab-inner.sh`, `analyze.py`, `vdfgrab.c`), os logs do VDF, as exportações e as amostras de cada
variante estão em `/mnt/hdd_cache/temp_archive/VideoDuplicateFinder/native-vs-process-20261210/`.
