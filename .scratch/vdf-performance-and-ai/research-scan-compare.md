# VDF 4.1.1 no sestower: como acelerar o scan e a comparação

Pesquisa de 10/12/2026. Observações no sestower feitas por volta de 14:15 (GMT-3), somente leitura.
Fontes: código upstream do VDF 4.1.1 (extraído, lido, nunca compilado nem executado), este
repositório, o projeto vizinho `ses_ai_server` e documentação oficial. Caminhos `VDF.Core/...`,
`VDF.CLI/...` e `VDF.Benchmarks/...` referem-se ao código upstream 4.1.1. Lista completa de fontes no fim.

> **Atualização de 10/12/2026, 17h30.** Duas recomendações abaixo foram superadas por medições da
> mesma data, registradas no [plano](adoption-plan.md). O binding nativo (recomendação 3) foi
> rejeitado porque gera amostras diferentes das do caminho CLI. O gargalo medido é a CPU, não o
> disco, e 3 leituras por disco (recomendação 1) levariam a cerca de 30 ffmpeg simultâneos, faixa
> em que cada um recebe menos de um core. Por isso `MaxDegreeOfParallelism` fica em 10.

## 1. Resumo: as 5 recomendações principais

1. **Corrigir a classificação dos discos e a concorrência por HDD (só configuração, sem risco para
   o resultado).** O `Settings.json` em uso marca `/mnt/cache` como `HDD`, mas ele é um NVMe WD Red
   SN700, e marca `disk8`, `disk13`, `disk17`, `disk18` e `disk19` como `SSD`, mas os cinco são HDDs
   Seagate de 16 TB (`/var/local/emhttp/disks.ini`, `rotational="1"`). Com `HddMaxDegreeOfParallelism=1`,
   cada HDD processa um arquivo por vez, e um arquivo só avança uma amostra por vez. Como a amostragem
   é limitada por CPU (decodificação), o disco fica ocioso e o fim do scan tende a uma cauda longa
   com poucos núcleos ocupados. Recomendação: `/mnt/cache` = `SSD`, todos os discos do array = `HDD`,
   `HddMaxDegreeOfParallelism` = 2 (depois 3, se o `iostat` mostrar folga) e medir.
2. **Ligar o binding nativo do FFmpeg com um patch de timeout (configuração + patch, risco baixo a
   médio para o resultado, que precisa ser medido).** O `Settings.json` real tem
   `UseNativeFfmpegBinding:false`, ao contrário do default do repositório. Por isso o VDF inicia **um
   processo ffmpeg por amostra**: com `Thumbnails:20`, são 20 processos por arquivo, cada um abrindo,
   sondando e buscando no arquivo de novo. O caminho nativo abre o arquivo uma vez e percorre as 20
   posições com o mesmo decodificador. Ele já decodifica com uma thread (o default de `threads` na
   libavcodec é 1). O wrapper `/usr/local/bin/ffmpeg` não se aplica a esse caminho, e nem precisa.
   Antes de ligar, aplicar um patch que leve o timeout por posição do `VideoStreamDecoder` (15 s fixos)
   para 120 s, igual ao `ffmpeg-timeout.patch`. Sem isso, cinco arquivos 4K seguidos que estourem
   15 s desligam o modo nativo pelo resto do scan.
3. **Dar CPU ao scan quando ele roda (política, sem risco para o resultado).** Cada ffmpeg filho roda
   com `ProcessPriorityClass.Idle`, ou seja nice 19, dentro de um contêiner com `cpu_shares: 256`. O
   host estava com load average de ~53 em 64 threads com o VDF parado. O scan só recebe a CPU que
   sobra, por desenho. Rodar o scan inicial numa janela ociosa (madrugada) ou subir temporariamente
   `cpu_shares` deve render mais do que qualquer patch. A medição de `schedstat` da seção 4 mostra
   quanto tempo cada ffmpeg espera na fila de execução.
4. **Fazer o povoamento inicial com o VDF.CLI, sem interface (mudança no modo de execução e no
   build da imagem, sem risco para o resultado se as opções forem passadas corretamente).** Um
   contêiner one-shot com `vdf-cli scan --db /config ...` agendado (User Scripts/cron) preenche o
   mesmo `ScannedFiles.db`. Depois, a GUI faz um rescan rápido (tudo em cache) e só compara. Isso
   também evita a extração de 20 miniaturas JPEG por item duplicado que a GUI faz depois de cada
   comparação (`GeneratePreviewThumbnails:true`). A imagem precisa publicar também
   `VDF.CLI/VDF.CLI.csproj`, e o CLI tem armadilhas de opções (seção 6).
5. **Não investir agora em NVDEC nem em ONNX Runtime na GPU dentro desta imagem.** A imagem é
   Alpine/musl. O FFmpeg foi compilado sem ffnvcodec/nvdec/cuvid, o pacote `onnxruntime` do Alpine
   não tem provider de GPU, e as bibliotecas do driver NVIDIA (libcuda, libnvcuvid) são para glibc.
   A medição do `ses_ai_server` no próprio sestower mostrou NVDEC **mais lento** que CPU para amostras
   esparsas com um processo por amostra, que é exatamente o padrão do VDF. Só faz sentido reavaliar
   depois de medir quanto da biblioteca é 4K AV1/VP9/HEVC. Para isso seria preciso uma imagem glibc
   (por exemplo, base Debian), FFmpeg com nvdec e decodificação nativa em processo.

Decisões que dependem do usuário estão na seção 7. A principal: se aceita mudar parâmetros que
alteram o resultado (número de amostras, busca só em keyframe) para ganhar velocidade.

## 2. O pipeline de scan como ele é

### 2.1 Configuração efetiva no sestower

Lida em `/mnt/data/appdata/VideoDuplicateFinder/Settings.json` (somente leitura):

| Chave (GUI) | Valor | Efeito |
| --- | --- | --- |
| `Includes` | `/mnt/disk1..19/siterip/youtube` + `/mnt/cache/siterip/youtube` | caminhos diretos, sem shfs |
| `UseNativeFfmpegBinding` | **false** | caminho por processo (o default em `rootfs/defaults/Settings.json` é `true`, mas só é copiado quando não existe Settings.json, `rootfs/etc/cont-init.d/55-vdf.sh:7`) |
| `HardwareAccelerationMode` | 0 = `none` | `VDF.Core/FFTools/FFHardwareAccelerationMode.cs:18-19` |
| `Thumbnails` | **20** | 20 posições por vídeo (`ThumbnailCount`) |
| `MaxDegreeOfParallelism` | 10 | orçamento das leituras de mídia |
| `HddMaxDegreeOfParallelism` | 1 | arquivos simultâneos por drive lento |
| `MatchingMaxDegreeOfParallelism` | 0 | automático |
| `DriveTypeOverrides` | disk8/13/17/18/19 = SSD, demais e `/mnt/cache` = HDD | **invertido em 6 casos** (ver 2.4) |
| `UsePHash` / `CombineGrayPHash` | true / true | gray + pHash na mesma passada |
| `Percent` | **99** | limiar muito estrito |
| `PercentDurationDifference` | 20 | janela de duração de ±20 % |
| `IgnoreBlackPixels` | true | |
| `UseAiMatching` / `EnableAiPartialDetection` | false / false | IA desligada hoje |
| `GeneratePreviewThumbnails` | true | miniaturas JPEG depois da comparação |
| `IncludeImages` | false | |

Estado do volume `/config`: `ScannedFiles.db` com 122.061.827 bytes. O log da sessão das 13:58
diz "55,481 files" importados. Havia 27 arquivos `scan-inflight-*.txt`, todos com 0 bytes. O contêiner
estava parado com `Exited (137)`, `OOMKilled=false`, `FinishedAt=2026-12-10T17:03:27Z` (14:03:27 GMT-3).

Inferência, a confirmar: 122 MB / 55.481 entradas ≈ 2,2 KB por entrada. Cada amostra guarda 1.024
bytes de cinza (32×32) e o banco é MemoryPack sem compressão (`VDF.Core/Utils/DatabaseUtils.cs:223-267`).
Um arquivo totalmente amostrado com 20 posições ocuparia ≥ 20 KB. Portanto, a maior parte da
biblioteca provavelmente ainda **não foi amostrada**, e o custo dominante hoje é o povoamento inicial,
não os rescans.

### 2.2 Passos por arquivo

1. **Descoberta.** `BuildFileList` percorre cada include com `FileUtils.GetFilesRecursive`. Para cada
   arquivo, procura a entrada no banco pelo caminho (`VDF.Core/ScanEngine.cs:685-751`). A identidade
   é o caminho exato (`VDF.Core/FileEntry.cs:179-186`).
2. **Invalidação do cache.** Se o tamanho mudou, a entrada é refeita. Se só as datas mudaram, o VDF
   calcula o OsHash e mantém a análise quando ele bate (`ScanEngine.cs:759-778`). Se o caminho é novo
   mas existe uma entrada do mesmo tamanho cujo caminho sumiu e o OsHash bate, a entrada é
   reaproveitada como movida (`ScanEngine.cs:785-822`). Isso cobre o mover do Unraid (`/mnt/cache` →
   `/mnt/diskN`) sem nova decodificação. Arquivos inalterados não são decodificados de novo:
   `GetGrayBytesFromVideo` retorna cedo quando nenhuma posição falta (`FfmpegEngine.cs:1011-1021`).
3. **Exclusões persistentes.** Arquivos com `ThumbnailError` ou `TooDark` são pulados em todo scan
   enquanto `AlwaysRetryFailedSampling=false` (`ScanEngine.cs:853-856, 1036-1039`).
4. **OsHash** uma vez por entrada (`ScanEngine.cs:1061-1062`).
5. **ffprobe**: um processo por arquivo novo (`-show_format -show_streams`, timeout de 15 s;
   `FFProbeEngine.cs:33, 46-52`; chamado em `ScanEngine.cs:1118-1129`). O resultado fica no banco
   (`mediaInfo`).
6. **Amostragem.** As posições são `k/(N+1)` da duração, com k = 1..N (`ScanEngine.cs:510-518`). A
   chave no banco é `duração × posição` em segundos (`FileEntry.cs:171-178`).
   - **Caminho por processo** (o atual, `UseNativeFfmpegBinding=false`): um laço sequencial por
     posição, com **um processo ffmpeg por amostra** (`FfmpegEngine.cs:1056-1109` →
     `GetThumbnail`). Argumentos: `-hide_banner -loglevel error -nostdin [-hwaccel X] -ss <pos> -i <arquivo>
     -vf scale=32:32:flags=bicubic,format=gray -f rawvideo -pix_fmt gray -frames:v 1 pipe:1`
     (`FfmpegEngine.cs:701-743, 653-657`). O executável é resolvido pelo PATH, então o wrapper
     `rootfs/usr/local/bin/ffmpeg:7` acrescenta `-threads 1 -filter_threads 1`. Timeout por chamada:
     120 s com o patch (`src/vdf/ffmpeg-timeout.patch`). Prioridade: `Idle` (`FFToolsUtils.cs:29-31`).
   - **Caminho nativo** (`UseNativeFfmpegBinding=true` e bibliotecas carregáveis): FFmpeg.AutoGen
     8.1.0 (`VDF.Core/VDF.Core.csproj:19`) chama a libavformat/libavcodec dentro do processo .NET. O
     arquivo é aberto **uma vez**, e o `VideoStreamDecoder` e o contexto swscale são reusados para
     todas as posições (`FfmpegEngine.cs:292-402`). Se o lote falhar, o VDF volta para o caminho por
     processo nas posições que faltam (`FfmpegEngine.cs:1028-1053`).
7. **pHash** calculado na hora a partir do cinza 32×32 (`FfmpegEngine.cs:368, 1094`).
8. **Checkpoint**: o banco inteiro é salvo a cada `DatabaseCheckpointIntervalMinutes=5`, por
   serialização em streaming para `ScannedFiles_new.db` seguida de `File.Move`
   (`DatabaseUtils.cs:223-229`).
9. **Depois da comparação**, na GUI com `GeneratePreviewThumbnails`, mais um ffmpeg por posição por
   item duplicado (20 por item), sequencial por item, com paralelismo global `MaxDegreeOfParallelism`
   (`ScanEngine.cs:2836-2900`).

Processos por arquivo novo, no modo atual: 1 ffprobe + 20 ffmpeg, e cada ffmpeg faz abertura,
`find_stream_info`, busca e decodificação. No modo nativo: 1 ffprobe e nenhum ffmpeg.

### 2.3 Busca: por que cada amostra custa caro

- No processo, `-ss` antes de `-i` busca o ponto de busca anterior (keyframe) e, com
  `-accurate_seek` (o default), **decodifica e descarta** o trecho até a posição
  ([ffmpeg.html, -ss](https://ffmpeg.org/ffmpeg.html#Main-options)). O ffmpeg CLI soma o `start_time`
  do arquivo ao alvo (`fftools/ffmpeg_demux.c`, `timestamp += ic->start_time`).
- No caminho nativo: `av_seek_frame(..., AVSEEK_FLAG_BACKWARD)` e depois decodificação até
  `pts >= alvo` (`VideoStreamDecoder.cs:185-267`). É a mesma semântica exata, mas o alvo é o PTS
  absoluto, **sem somar `start_time`**. Isso só difere em arquivos cujo stream não começa em 0.
- O custo dominante é a decodificação de entrada (lead-in) do keyframe até o alvo. O commit `152a4a4`
  registra ~12 CPU-s por amostra em 4K AV1/VP9 a 60 fps com uma thread. Esse custo existe nos dois
  caminhos. O caminho nativo economiza a criação do processo, a abertura e a sondagem, não o lead-in.

### 2.4 Paralelismo da amostragem

- As entradas são agrupadas pelo ponto de montagem (`DriveScanPlanner.PartitionByDrive`,
  `VDF.Core/Utils/DriveScanPlanner.cs:126-145, 170-199`). Cada drive tem seu próprio
  `Parallel.ForEachAsync`, e todos os drives rodam ao mesmo tempo (`ScanEngine.cs:1213-1240`).
- Concorrência por drive (`DriveScanPlanner.cs:367-383`): o orçamento é `MaxDegreeOfParallelism`
  (10). Drives "rápidos" dividem esse orçamento (`10 / nº de rápidos`), e cada drive "lento" recebe
  `HddMaxDegreeOfParallelism` (1), somado por fora do orçamento.
- No sestower, hoje: 5 "SSD" × 2 + 15 "HDD" × 1 = **até 25 arquivos simultâneos**, cada um com uma
  amostra (um ffmpeg de 1 thread) por vez. Os 27 arquivos `scan-inflight-*` batem com essa ordem de
  grandeza.
- Classificação real dos discos (somente leitura, `/var/local/emhttp/disks.ini` e `lsblk`): disk8 =
  `ST16000VN001`, disk13/17/18/19 = `ST16000NT001`, todos `rotational="1"`. `cache` = `WD Red SN700
  1000GB`, `nvme3n1`, `rotational="0"`. Os overrides estão invertidos nesses seis casos. Talvez tenha
  sido de propósito, para dar concorrência 2 aos discos de 16 TB, que devem ter mais arquivos (ver seção 7).
- Consequência estrutural: quando os drives menores terminam, sobram poucos laços, cada um com 1
  arquivo e 1 thread. A cauda do scan usa poucos núcleos, mesmo com CPU livre.
- O contêiner vê 32 CPUs lógicas (`cpuset: "16-31,48-63"`, `docker-compose.yml:13`). O .NET respeita
  o cpuset em `Environment.ProcessorCount`.

### 2.5 Aceleração por hardware nesta imagem

- O FFmpeg 8.0.3 foi compilado com `--enable-vaapi --enable-vdpau --enable-vulkan`, libvpl e dav1d
  (`src/ffmpeg/build.sh:109-119, 51-54`), **sem** ffnvcodec/nvdec/cuvid. Logo, `cuda` não existe.
- Na NVIDIA, VAAPI exige o nvidia-vaapi-driver, e VDPAU e Vulkan exigem bibliotecas userspace do
  driver NVIDIA. Todas são binários glibc injetados pelo nvidia-container-toolkit. A NVIDIA só
  qualifica CUDA em distribuições glibc, e Alpine/musl não aparece na lista
  ([CUDA Installation Guide, 2.1](https://docs.nvidia.com/cuda/cuda-installation-guide-linux/index.html)).
  Não encontrei evidência de que essas bibliotecas carreguem em musl. Considero não funcional sem
  `gcompat` ou uma base glibc (não testado).
- Mesmo com uma base glibc: Vulkan no caminho nativo é desviado de propósito para software, por
  causa de segfaults em NVIDIA (`FfmpegEngine.cs:141-160`). No caminho por processo, cada amostra
  criaria um contexto CUDA novo. A NVIDIA documenta que o custo de inicialização por processo é
  significativo em jobs curtos ([NVIDIA, FFmpeg with NVIDIA GPU](https://docs.nvidia.com/video-technologies/video-codec-sdk/13.0/ffmpeg-with-nvidia-gpu/index.html)).
- Evidência local (`ses_ai_server`, sestower, driver 620.73.04): extração NVDEC com um processo por
  amostra, 1080p H.264, GOP de 2 s. Com espaçamento de 30 s, buscas individuais custaram 2,58 s na
  RTX 3080 (3 amostras), e só o lote contínuo ajudou em espaçamentos densos
  (`ses_ai_server/.scratch/app-independent-jobs/qualification/nvdec-extraction-research.md`, tabela
  "Timings on Sestower"). No job completo, o CPU foi mais rápido em todos os seis casos controlados
  (`results-2026-11-28.md:72-79, 161-170`). Também lá: com só a RTX 3080 exposta, `h264_cuvid` deu
  `CUDA_ERROR_NO_DEVICE`, e foi preciso `--gpus all` + `CUDA_VISIBLE_DEVICES=<uuid>`
  (`nvdec-extraction-research.md`, "Reproducing").
- O VDF amostra de forma esparsa: espaçamento = duração/21, ou seja ~29 s num vídeo de 10 min. É o
  regime em que buscas individuais vencem os lotes.
- Suporte NVDEC: RTX 3080 decodifica H.264 8 bits, HEVC, VP9 e AV1 (8/10 bits). A GTX 1660 **não**
  decodifica AV1 ([NVIDIA support matrix](https://developer.nvidia.com/video-encode-and-decode-gpu-support-matrix-new)).
  O host tem as duas placas (`nvidia-smi`).
- O log do contêiner mostra `ERROR: driverInitFileInfo 599 result=11 ... init 685 result=11` na
  partida. Não identifiquei a origem. Pode ser uma biblioteca de vídeo tentando carregar o driver
  NVIDIA (não verificado).

### 2.6 O wrapper `-threads 1` e o caminho nativo

- O wrapper só afeta processos lançados pelo PATH: amostragem por processo, varredura densa da IA
  (`StreamDenseAiFrames`, `FfmpegEngine.cs:1193-1290`) e miniaturas. O ffprobe não é envolvido.
- O caminho nativo não passa pelo wrapper, mas já usa 1 thread: na libavcodec, o default de
  `threads` é 1 (`libavcodec/options_table.h`, `{.i64 = 1 }`). É o ffmpeg CLI que força `auto`
  (`fftools/ffmpeg_dec.c`, `av_dict_set(dec_opts, "threads", "auto", 0)`), e foi isso que o wrapper
  corrigiu. O VDF não altera `thread_count` (`VideoStreamDecoder.cs:65-71`).
- Onde o binding nativo procura as bibliotecas: diretório do ffmpeg resolvido (`/usr/local/bin`,
  onde está o wrapper), `../lib`, a pasta do app e, por fim, `dlopen` pelo nome com versão
  (`FFmpegHelper.cs:43-110`). A imagem copia `libav*.so.*` para `/usr/lib` (`Dockerfile:103`), então
  o `dlopen` deve encontrá-las se os majors baterem com o FFmpeg.AutoGen 8.1.0. Não consegui ler o
  mapa de versões da tag 8.1.0. O pacote segue MAJOR.MINOR do FFmpeg
  ([NuGet](https://www.nuget.org/packages/FFmpeg.AutoGen/8.1.0)), e o FFmpeg 8.0 e 8.1 compartilham
  majors, mas isso **precisa ser confirmado**. Se não carregar, o VDF registra uma vez
  "FFmpeg shared libraries are present but could not be loaded" e volta ao modo processo
  (`FFmpegHelper.cs:178-203`).

### 2.7 Robustez que afeta o desempenho

- O timeout nativo por posição é de **15 s** fixos (`VideoStreamDecoder.cs:32`, construído sem
  timeout em `FfmpegEngine.cs:314`). O patch atual só mudou o caminho por processo.
- Cinco falhas nativas consecutivas desligam o modo nativo pelo resto do scan
  (`FfmpegEngine.cs:64, 94-104`).
- Uma falha nativa classificada como arquivo corrompido, em decodificação por software, não é
  repetida por processo, e o arquivo ganha `ThumbnailError` permanente (`FfmpegEngine.cs:413-415,
  1037-1049`).
- Um crash nativo derruba o processo inteiro. Os breadcrumbs `scan-inflight-N.txt` colocam os
  arquivos que estavam em processamento em quarentena (`ThumbnailError`) no scan seguinte
  (`ScanCrashJournal.cs`, `ScanEngine.cs:623-683`). Um encerramento limpo (ProcessExit) apaga os
  breadcrumbs. No último stop eles ficaram com 0 bytes, ou seja inocentes, mas um SIGKILL antes do
  ProcessExit poria até ~25 arquivos bons em quarentena.

## 3. A comparação

- **Lista.** Entram as entradas válidas com `mediaInfo` e todas as N amostras. Cada uma ganha um
  "snapshot" em arrays (`TryBuildCompareSnapshot`, `ScanEngine.cs:1409-1458, 1661-1699`).
- **Candidatos.** Com ≥ 5.000 vídeos (`BucketActivationThreshold`, `ScanEngine.cs:60`), os vídeos
  vão para baldes de 1 s de duração. Cada entrada só compara com baldes dentro da tolerância de
  duração (±20 %) e com índice maior (triângulo superior) (`ScanEngine.cs:1718-1739, 1865-1893,
  1967-2001`). Continua sendo O(n²) dentro da janela de duração, só reduzido pelo filtro de duração.
  Abaixo de 5.000 vídeos, a comparação é linear todos-contra-todos.
- **Por par**: duração → filtro de pasta → gray e pHash (modo combinado, `ScanEngine.cs:1561-1577`).
  - Gray: diferença percentual média de 20 × 1.024 bytes, com saída antecipada quando a soma passa
    do limite (`ScanEngine.cs:1632-1647`). Com `IgnoreBlackPixels`, usa AVX2 com máscara
    (`GrayBytesUtils.cs:72-129`); o EPYC 7502 (Zen 2) tem AVX2.
  - pHash: 20 distâncias de Hamming de 64 bits com quórum de 60 % e saída antecipada quando o quórum
    fica inalcançável (`ScanEngine.cs:1585-1630`).
  - Links físicos: `AreSameFile` só quando tamanho e duração são iguais (`ScanEngine.cs:1853-1859`).
- **Paralelismo**: `MatchingMaxDegreeOfParallelism=0` → automático =
  `min(n − 2, ceil(0,8·n))` = **26 workers** com 32 CPUs (`ScanEngine.cs:168-177`). O merge de
  grupos fica sob um lock global (`ScanEngine.cs:1741-1803`), barato a não ser que haja muitos
  duplicados.
- **Custo esperado**: não medido. Com ±20 % de janela, a fração de pares candidatos depende da
  distribuição de durações. Cada par custa poucas centenas de nanossegundos a alguns microssegundos
  (SIMD + saída antecipada com `Percent=99`). Para ~55 mil vídeos, a ordem de grandeza esperada são
  minutos, não horas. Por isso a comparação **não deve** ser o gargalo. Confirmação: as linhas de
  log "Scanning for duplicates in N files" e o tempo até o fim da fase (seção 4, M1).
- **Memória**: o banco inteiro fica em memória; com 20 × 1 KB por entrada, ~1,1 GB para 55 mil
  arquivos totalmente amostrados. O host tinha 40 GB `available` (`free -g`).

### 3.1 Caminho de IA (desligado hoje)

- **Modelo**: `dinov2-small-int8.onnx` (exportação quantizada do Xenova/dinov2-small), entrada
  224×224 RGB e embedding CLS normalizado, guardado em int8 com 384 bytes (`AiComponents.cs:44-51`,
  `OnnxEmbedder.cs:22-105`, `EmbeddingMath.cs:23-37`).
- **Geração**: no scan, cada posição que precisa de embedding produz um quadro RGB 224 do mesmo
  decode (nativo: mesmo frame, conversor extra, `FfmpegEngine.cs:371-378`). No modo processo, um
  único ffmpeg com `split` gera cinza e RGB (`FfmpegEngine.cs:1061-1079`).
- **Inferência**: **uma** thread consumidora, lotes de até 16, fila limitada a 256 quadros
  (`EmbeddingPipeline.cs:47, 86-118`). A fila cheia aplica contrapressão nos decodificadores, então
  inferência lenta trava o scan inteiro.
- **Execution provider**: nenhum é adicionado (`grep AppendExecutionProvider` vazio), logo CPU.
  `IntraOpNumThreads = clamp(ProcessorCount/2, 1, 8)` = **8** no sestower (`OnnxEmbedder.cs:49`).
- **Runtime na imagem**: pacote `onnxruntime` do Alpine (`Dockerfile:79`, patch
  `use-system-onnxruntime.patch`). No v3.24 é a versão 1.24.4-r1, só com dependências musl/abseil/
  protobuf e nenhuma de CUDA/TensorRT ([pkgs.alpinelinux.org v3.24](https://pkgs.alpinelinux.org/package/v3.24/community/x86_64/onnxruntime)).
  O CUDA EP só vem em `onnxruntime-gpu` / `Microsoft.ML.OnnxRuntime.Gpu` e exige CUDA 12.x e cuDNN 9
  ([ORT CUDA EP](https://onnxruntime.ai/docs/execution-providers/CUDA-ExecutionProvider.html)),
  ou seja, glibc.
- **Custo**: não medido. Ordem de grandeza: ViT-S/14 com 257 tokens custa vários GFLOPs por quadro.
  Com 55 mil × 20 = 1,1 milhão de quadros, uma CPU com 8 threads pode levar horas a dezenas de
  horas. Medir com a linha "AI embeddings computed for this scan: N" e o tempo da etapa "AI
  embedding" (`ScanEngine.cs:356-372`).
- **Comparação densa**: o produto int8 vetorizado custa pouco por par (`EmbeddingMath.cs:43-61`) e
  só roda quando o par falha no clássico (`ScanEngine.cs:1528-1540`). Os embeddings ficam no sidecar
  `UnionEmbeddings.db`, validado por tamanho + mtime (`UnionEmbeddingStore.cs:17-55`).
- **IA parcial** (`EnableAiPartialDetection`): varredura densa com `-skip_frame nokey` de até 400
  quadros por arquivo, um ffmpeg contínuo por arquivo (`ScanEngine_AiPartial.cs:28-38`,
  `FfmpegEngine.cs:1178-1210`). Os pares são todos-contra-todos com filtro de razão de duração
  (`ScanEngine.cs:2108-2150`), o embedder é compartilhado sob lock (`ScanEngine_AiPartial.cs:78, 133`)
  e há pré-filtro LSH por sinal (`ScanEngine_AiPartial.cs:252-330`). É a opção mais cara de todas.

## 4. Hipóteses de gargalo no sestower e como confirmar

| # | Hipótese | Evidência atual | Medição que confirma ou descarta |
| --- | --- | --- | --- |
| H1 | **CPU de decodificação (lead-in)** domina: codecs pesados (4K AV1/VP9) com GOP longo | commit `152a4a4`: ~12 CPU-s por amostra em 4K AV1/VP9 | Durante o scan, para cada ffmpeg: `ps -o pid,etimes,times,args` e `/proc/<pid>/schedstat` (campo 1 = ns rodando, campo 2 = ns na fila). Se rodando ≈ tempo decorrido, é CPU. Depois, cruzar o tempo por arquivo com codec/resolução (`mediaInfo` via `vdf-cli db export`) |
| H2 | **Contenção de CPU no host**: nice 19 + `cpu_shares 256` + load ~53 | load 52,76 com o VDF parado; `FFToolsUtils.cs:29-31` | O mesmo `schedstat`: se o campo 2 (espera na fila) for grande, falta CPU. `mpstat -P 16-31,48-63 5` e `docker stats` no host |
| H3 | **Concorrência 1 por HDD deixa CPU ociosa e cria uma cauda longa** | `HddMaxDegreeOfParallelism=1`; amostras sequenciais por arquivo | Linhas "Drive '…': N file(s), concurrency X" no log; `iostat -x 5` nos `sd*` do array e no `nvme3n1`: `%util` baixo com CPU livre confirma |
| H4 | **I/O de HDD** (seek + leitura do GOP, moov no fim do MP4) | não medido | `iostat -x 5`: `%util` perto de 100 % e `r_await` alto nos discos do scan. `ps` mostrando ffmpeg com tempo decorrido ≫ CPU + espera na fila |
| H5 | **Overhead por processo** (spawn + abertura + sondagem ×20 por arquivo) | modo processo ativo | A/B em cópia de trabalho: mesmos ~50 arquivos em modo processo e em modo nativo, comparando o tempo total ("Finished gathering hashes" no log) |
| H6 | **Comparação** lenta | improvável (SIMD, baldes, 26 workers) | Tempo entre "Scanning for duplicates in N files" e o fim da fase; `VDF.Benchmarks -- --probe-compare` (sintético, sem I/O) num ambiente de desenvolvimento |
| H7 | **Miniaturas da GUI** pós-comparação | `GeneratePreviewThumbnails:true`, 20 JPEG por item | Linha "Thumbnail loading: starting for N item(s)" e o tempo até terminar (`ScanEngine.cs:2842`) |
| H8 | **Inferência de IA** (se ligada) | 1 consumidor, 8 threads, fila de 256 | Tempo da etapa "AI embedding" e a contagem "AI embeddings computed"; `top -H` no VDF.GUI (threads do ORT a ~800 % com decodificadores bloqueados) |

Notas para as medições:

- `kernel.task_delayacct` está 0 no sestower, então não há atraso de bloco por tarefa. Use
  `schedstat` + `iostat` (os dois existem: `/usr/bin/iostat`, `/usr/bin/pidstat`). Ler `/proc` e
  rodar `iostat` no host é somente leitura.
- Benchmarks upstream (para rodar fora do sestower, a partir de um build confiável):
  `dotnet run -c Release --project VDF.Benchmarks -- --probe-decoder-reuse` mede quanto do custo
  por posição é abertura/sws versus busca + decodificação (`VDF.Benchmarks/Scenarios/DecoderReuseProbe.cs`).
  `-- --probe-compare` mede a fase de comparação com corpus sintético (`ComparePhaseProbe.cs`).
  `Micro/GrayBytesBench.cs` e `PerceptualHashBench.cs` usam BenchmarkDotNet.
- Logs internos com tempo: "Memory: …" a cada fase (`ScanEngine.cs:143`), "Drive '…'"
  (`ScanEngine.cs:1236`), "Matching settings" e "Matching concurrency" (`ScanEngine.cs:1708-1714`) e
  os tempos de fase (`ScanEngine.cs:346, 372`).
- O A/B de H5 deve rodar numa cópia de trabalho em `/mnt/data/temp_appdata/VideoDuplicateFinder/<trabalho>-<data>/`,
  com um include pequeno de teste, nunca contra o `/config` real (regra das pastas de trabalho do Unraid).

## 5. Melhorias ranqueadas

Tipos: **config** (Settings.json/GUI), **patch** (novo `src/vdf/*.patch`), **modo** (outra forma
de rodar), **imagem** (Dockerfile/build). "Fidelidade" diz se os duplicados encontrados podem mudar.

| # | Mudança | Ganho esperado | Esforço | Risco operacional | Fidelidade | Tipo | Evidência |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | `DriveTypeOverrides`: `/mnt/cache`=SSD, disk8/13/17/18/19=HDD; `HddMaxDegreeOfParallelism`=2 (testar 3). Opcional: `MaxDegreeOfParallelism` para a fatia do NVMe | Até ~2× por drive enquanto houver CPU livre; cauda bem mais curta | Mínimo | Baixo: mais seeks por disco; medir `iostat` | **Nenhuma** | config | 2.4; `DriveScanPlanner.cs:367-383`; `disks.ini` |
| 2 | Rodar o povoamento inicial numa janela ociosa e/ou subir `cpu_shares` durante ela | Proporcional à CPU liberada; com load ~53 no host, pode ser o maior fator | Mínimo | Disputa com outros serviços na janela | Nenhuma | config/operação | `FFToolsUtils.cs:29-31`; `docker-compose.yml:12-13`; `uptime` |
| 3 | Patch: timeout nativo por posição 15 → 120 s (`VideoStreamDecoder` ou chamada em `FfmpegEngine.cs:314`), e então `UseNativeFfmpegBinding=true` | Elimina 19 de 20 spawns + aberturas + sondagens por arquivo; maior em vídeos curtos/1080p, menor em 4K de GOP longo (o lead-in continua) | Baixo (patch de 1 linha + teste) | Médio: crash nativo derruba a GUI (há quarentena); com timeout, volta ao modo processo | **A medir**: `start_time` não somado e flags de swscale possivelmente diferentes; com `Percent=99` e banco já misto, comparar `export-graybytes` dos dois modos nos mesmos arquivos | patch + config | 2.2, 2.3, 2.7 |
| 4 | VDF.CLI headless agendado para o povoamento (seção 6) | Sem a GUI (Avalonia/VNC) e sem miniaturas pós-scan; roda sem supervisão na janela ociosa | Médio (publicar o CLI na imagem, script, contêiner one-shot) | Não rodar junto com a GUI no mesmo `/config` | Nenhuma, se as opções forem equivalentes | modo + imagem | `VDF.CLI/Commands/*` |
| 5 | `GeneratePreviewThumbnails=false` (ou miniaturas sob demanda) | Remove 20 decodes JPEG por item duplicado em cada comparação | Mínimo | Revisão visual pior na GUI | Nenhuma no matching | config | `ScanEngine.cs:2836-2900` |
| 6 | `MatchingMaxDegreeOfParallelism`=30 | Pequeno (comparação ≈ minutos) | Mínimo | Nenhum | Nenhuma | config | `ScanEngine.cs:168-177` |
| 7 | Se a IA for ligada: patch para tornar `IntraOpNumThreads` configurável (por exemplo, 16) | Até ~2× na inferência com CPU livre (não medido, pode esbarrar em banda de memória) | Baixo | Mais contenção com os decodificadores | Nenhuma (mesmo modelo int8) | patch | `OnnxEmbedder.cs:49`; `EmbeddingPipeline.cs:47` |
| 8 | Reduzir `Thumbnails` (20 → 8–10) | Linear: ~2–2,5× menos decodes por arquivo | Mínimo | Reamostragem completa (as chaves de posição mudam) | **Muda**: menos amostras, mais risco de falso positivo/negativo com `Percent=99` | config | `ScanEngine.cs:510-518`; `FileEntry.cs:173-178` |
| 9 | Patch: amostrar o keyframe anterior (`-noaccurate_seek` / no nativo, parar no primeiro frame decodificado) | Enorme em 4K de GOP longo (sem lead-in) | Médio | Banco inteiro incompatível: refazer | **Quebra**: o quadro amostrado depende do GOP de cada codificação; cópias re-encodadas param de bater a 99 % | patch | [ffmpeg -ss](https://ffmpeg.org/ffmpeg.html#Main-options) |
| 10 | Patch experimental: `skip_frame=noref` durante o lead-in no caminho nativo, voltando a `default` perto do alvo | Até ~50 % do lead-in em H.264 com B-frames não-referência; pouco em VP9/AV1 (quase todos os quadros são referência; o libdav1d lê a opção só na abertura, a confirmar) | Alto | Correção sutil | Deveria ser bit-idêntico (quadros não-referência não afetam os outros), mas **exige qualificação byte a byte** | patch | [ffmpeg-codecs skip_frame](https://ffmpeg.org/ffmpeg-codecs.html) |
| 11 | Imagem glibc (Debian) + FFmpeg com nvdec + decodificação nativa com `cuda` + ORT GPU | Alto só no subconjunto 4K AV1/VP9/HEVC e na IA; possivelmente negativo em 1080p H.264 com amostras esparsas | Muito alto (rebase, pacotes CUDA/cuDNN grandes, qualificação) | Alto: crashes de driver em processo (#799/#863 citados no código) | A medir (decodificadores conformes são exatos; a conversão NV12/P010 → cinza precisa de verificação) | imagem + config | 2.5; `ses_ai_server` |
| 12 | `docker stop -t 60` (ou maior) para parar o scan | Evita quarentena falsa de arquivos em processamento | Mínimo | Nenhum | Evita perder arquivos para `ThumbnailError` | operação | `ScanCrashJournal.cs`; 2.7 |

Ordem sugerida: medir H1–H4 (uma sessão de scan com `iostat`/`schedstat`) → 1 + 2 + 5 → A/B de
fidelidade e tempo do item 3 numa cópia de trabalho → 3 → 4. Os itens 8–11 só depois das decisões da seção 7.

## 6. Modo headless: VDF.CLI ou VDF.Web

**VDF.CLI 4.1.1** pode substituir a GUI no scan agendado:

- Comandos: `scan`, `compare`, `scan-and-compare` (com ações de deleção opcionais e `--dry-run`),
  `mark`, `db` (`clean`, `clear`, `export`, `export-graybytes`) (`VDF.CLI/Commands/*.cs`,
  `DatabaseCommand.cs:24-176`).
- Banco: `--db <pasta>` define `CustomDatabaseFolder` (`SharedOptions.cs:84, 230-231`). Apontado
  para `/config`, o CLI usa o mesmo `ScannedFiles.db` da GUI, e o salvamento acontece antes do sinal
  de fim (`ScanEngine.cs:373-380`).
- Configurações: `--settings <json>` desserializa o **`Settings` do core** (`ScanRunner.cs:125-137`),
  cujo esquema é diferente do `Settings.json` da GUI. Os nomes são os de `VDF.Core/Settings.cs`:
  `ThumbnailCount` (não `Thumbnails`), `UsePHashing`, `CombineGrayscaleAndPHash`,
  `PHashRequiredMatchingSampleRatio` (0,6, não 60), `HddMaxDegreeOfParallelism`, `DriveTypeOverrides`,
  `IgnoreBlackPixels`, `ExcludeHardLinks`, `PercentDurationDifference`, `UseNativeFfmpegBinding`.
  Sem `ThumbnailCount: 20`, o default 1 (`Settings.cs:86`) amostraria posições diferentes.
- **Armadilha**: opções com `DefaultValueFactory` sempre valem sobre o JSON, porque o comentário
  em `SharedOptions.cs:200-204` diz que um option registrado sempre produz um resultado implícito.
  São elas `--parallelism` (1), `--percent` (96), `--threshold` (5), `--matching-parallelism` (0),
  `--phash-sample-ratio` (0,6), `--hardware-accel` (none) e `--checkpoint-interval` (5)
  (`SharedOptions.cs:63-83, 104-118, 174-177`). Passe explicitamente `--parallelism 10 --percent 99`
  etc. As booleanas sem default (`--native-ffmpeg`, `--use-phash`, `--combined-matching`) só valem
  quando passadas.
- Na imagem: `src/vdf/build.sh:74-79` publica só `VDF.GUI`. Seria preciso um segundo
  `dotnet publish VDF.CLI/VDF.CLI.csproj -r linux-musl-x64 --self-contained`. Os patches no
  `VDF.Core` (timeout, ONNX do sistema, sem download do FFmpeg) valem automaticamente para o CLI.
- Execução: um contêiner one-shot da mesma imagem com entrypoint do CLI, mesmos volumes, cpuset e
  usuário 99:100, disparado por User Scripts/cron numa janela ociosa. **Nunca junto com a GUI**:
  os dois reescrevem o mesmo `ScannedFiles.db`. Saída do `compare` em `--format json/csv`, que a GUI
  não importa. O caminho prático é o CLI só fazer `scan` e a GUI fazer o rescan rápido + comparação +
  revisão.
- Alternativa sem CLI: a GUI já tem scan agendado (`EnableScheduledScan`, `ScheduledScanTime`,
  `VDF.GUI/Data/SettingsFile.cs:668-679`, timer em `MainWindowVM.cs:112`), mas exige o contêiner no
  ar, e hoje ele é iniciado à mão (`restart: "no"`, `docker-compose.yml`).

**VDF.Web 4.1.1** é uma interface web Blazor (scan, resultados, miniaturas, autenticação). O
Dockerfile upstream usa `mcr.microsoft.com/dotnet/aspnet:10.0` (Debian/glibc) + `ffmpeg` do apt
(`VDF.Web/Dockerfile:12-13`), e o banco fica em `/root/.local/state/VDF` (`docker-compose.yml`
upstream). Ela poderia substituir a GUI+VNC e, por ser glibc, abriria caminho para o item 11. Mas
não tem agendamento (nenhum timer/cron em `VDF.Web/Services`), usa outro esquema de configuração
(`web-settings.json`) e seria outra imagem para manter. Não recomendo agora.

## 7. Perguntas que só o usuário pode decidir

1. Os overrides disk8/13/17/18/19 = SSD foram de propósito (concorrência 2 nos discos de 16 TB) e
   `/mnt/cache` = HDD foi engano? Recomendo corrigir para o real e usar `HddMaxDegreeOfParallelism` 2.
2. Por que `UseNativeFfmpegBinding` está `false` no `/config`? Se foi por crash ou erro conhecido,
   isso muda a recomendação 3.
3. O scan pode ter prioridade maior (cpu_shares, janela dedicada) durante o povoamento inicial?
4. Aceita trocar fidelidade por velocidade (itens 8–9: menos amostras, ou keyframe em vez da posição
   exata)? As duas opções obrigam a reamostrar.
5. Quer manter `Percent=99`? Esse limiar torna o resultado sensível a pequenas diferenças entre os
   caminhos nativo e processo.
6. A IA (`UseAiMatching`) vai ser usada? Na CPU desta imagem, ela pode dominar o tempo do scan. Na
   GPU, exige o rebase glibc do item 11.
7. Vale medir a mistura de codecs/resoluções (via `vdf-cli db export`) antes de decidir sobre NVDEC?

## 8. Fontes

Código upstream VDF 4.1.1 (pasta extraída no scratchpad da sessão):
`VDF.Core/ScanEngine.cs` (60, 131-179, 337-397, 500-683, 685-919, 1010-1248, 1383-1660, 1660-2035,
2108-2150, 2836-2900), `VDF.Core/ScanEngine_AiPartial.cs` (28-38, 78, 133, 252-330),
`VDF.Core/FFTools/FfmpegEngine.cs` (29-174, 292-402, 404-488, 490-850, 1007-1116, 1178-1290),
`VDF.Core/FFTools/FFProbeEngine.cs` (33-76), `VDF.Core/FFTools/FFToolsUtils.cs` (29-31, 118-163),
`VDF.Core/FFTools/FFHardwareAccelerationMode.cs`, `VDF.Core/FFTools/FFmpegNative/FFmpegHelper.cs`
(43-256), `.../VideoStreamDecoder.cs` (32-99, 170-292), `.../VideoFrameConverter.cs` (42-56),
`VDF.Core/Settings.cs`, `VDF.Core/FileEntry.cs` (171-186), `VDF.Core/DatabaseWrapper.cs`,
`VDF.Core/Utils/DatabaseUtils.cs`, `VDF.Core/Utils/DriveScanPlanner.cs`,
`VDF.Core/Utils/ScanCrashJournal.cs`, `VDF.Core/Utils/GrayBytesUtils.cs`, `VDF.Core/pHash/PHashCompare.cs`,
`VDF.Core/AI/{AiComponents,OnnxEmbedder,EmbeddingPipeline,UnionEmbeddingStore,EmbeddingMath}.cs`,
`VDF.Core/VDF.Core.csproj`, `VDF.CLI/Commands/{SharedOptions,ScanRunner,ScanAndCompareCommand,DatabaseCommand}.cs`,
`VDF.CLI/Dockerfile`, `VDF.Web/Dockerfile`, `docker-compose.yml`, `VDF.GUI/Data/SettingsFile.cs`,
`VDF.Benchmarks/{Program.cs,Scenarios/*}`.

Este repositório: `Dockerfile`, `docker-compose.yml`, `src/vdf/build.sh`, `src/vdf/ffmpeg-timeout.patch`,
`src/vdf/use-system-onnxruntime.patch`, `src/ffmpeg/build.sh`, `rootfs/usr/local/bin/ffmpeg`,
`rootfs/defaults/Settings.json`, `rootfs/etc/cont-init.d/55-vdf.sh`, `rootfs/startapp.sh`, commits
`152a4a4` e `6d19033`.

Sestower (somente leitura, ~14:15 GMT-3): `/mnt/data/appdata/VideoDuplicateFinder/{Settings.json,log.txt,ScannedFiles.*}`,
`docker inspect`/`docker logs VideoDuplicateFinder`, `nvidia-smi`, `nproc`, `free -g`, `uptime`,
`/proc/mounts`, `lsblk`, `/sys/block/*/queue/rotational`, `/var/local/emhttp/disks.ini`.

Projeto vizinho: `ses_ai_server/.scratch/app-independent-jobs/qualification/nvdec-extraction-research.md`,
`.../results-2026-11-28.md`, `ses_ai_server/.scratch/adaptive-nvdec-extraction/spec.md`.

Documentação oficial:
- FFmpeg: [ffmpeg.html (-ss, -filter_threads, -hwaccel)](https://ffmpeg.org/ffmpeg.html),
  [ffmpeg-codecs.html (threads, skip_frame)](https://ffmpeg.org/ffmpeg-codecs.html),
  [libavcodec/options_table.h 8.0](https://github.com/FFmpeg/FFmpeg/blob/release/8.0/libavcodec/options_table.h),
  [fftools/ffmpeg_dec.c 8.0](https://github.com/FFmpeg/FFmpeg/blob/release/8.0/fftools/ffmpeg_dec.c),
  [fftools/ffmpeg_demux.c 8.0](https://github.com/FFmpeg/FFmpeg/blob/release/8.0/fftools/ffmpeg_demux.c).
- NVIDIA: [FFmpeg with NVIDIA GPU](https://docs.nvidia.com/video-technologies/video-codec-sdk/13.0/ffmpeg-with-nvidia-gpu/index.html),
  [Video Encode/Decode support matrix](https://developer.nvidia.com/video-encode-and-decode-gpu-support-matrix-new),
  [CUDA Installation Guide for Linux](https://docs.nvidia.com/cuda/cuda-installation-guide-linux/index.html).
- ONNX Runtime: [CUDA Execution Provider](https://onnxruntime.ai/docs/execution-providers/CUDA-ExecutionProvider.html).
- Alpine: [onnxruntime v3.24](https://pkgs.alpinelinux.org/package/v3.24/community/x86_64/onnxruntime).
- [FFmpeg.AutoGen 8.1.0 no NuGet](https://www.nuget.org/packages/FFmpeg.AutoGen/8.1.0).

Não verificado: os majors exatos do FFmpeg.AutoGen 8.1.0, o carregamento de bibliotecas NVIDIA em
musl, a origem das linhas `driverInitFileInfo ... result=11`, todos os tempos de comparação e de
IA (estimativas) e a inferência de que a maior parte da biblioteca ainda não foi amostrada.
