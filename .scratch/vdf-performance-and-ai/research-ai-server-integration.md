# Integrar a IA do VDF 4.1.1 ao ses-ai-server

Pesquisa feita em 2026-12-10 (GMT-3). Só foram lidos arquivos em disco: nenhum servidor foi contatado e nada foi executado.

Revisões lidas:

- **VDF upstream 4.1.1**, código extraído em `C:/Users/saulo/AppData/Local/Temp/claude/s/975497634434/scratchpad/vdf-src-4.1.1`. Abaixo aparece como `vdf/`.
- **docker-video-duplicate-finder** no commit `97f8206`. Abaixo aparece como `img/`.
- **ses_ai_server** no commit `db878076`, de 2026-12-10 10:25 -03:00, que registra o deploy de produção de `main 1b717b01`. Abaixo aparece como `ses/`.

Toda afirmação traz `arquivo:linha`. As marcadas **[externo, não verificado]** vêm de conhecimento geral e não do código lido. Precisam ser confirmadas antes de entrar numa spec.

## 1. Resumo

**Recomendação.** Nenhuma capability atual do ses-ai-server produz os vetores que o VDF usa. É preciso um job genérico novo: **`image.embed`**. Ele implementa a metade de imagem do ticket K13 e registra como primeiro espaço o DINOv2-small int8 do VDF. Deve aceitar **frames RGB24 224×224 já reduzidos pelo VDF** e devolver vetores L2-normalizados em float32. O VDF quantiza esses vetores localmente.

No VDF, a integração é a opção (a). Um `IFrameEmbedder` substitui as duas construções diretas de `OnnxEmbedder`. Um `RemoteEmbedder` envia lotes grandes, e o VDF volta à CPU local quando o servidor falha. Os sidecars passam a registrar o espaço de embedding.

A opção (b), `video.sample_and_embed` com NVDEC, fica como fase 2 opcional e só para o passe denso. A opção (c) não é recomendada. A alternativa sem servidor é a (d): CUDA EP dentro do próprio container. Ela exige migrar a imagem de Alpine/musl para glibc.

**Pré-condição.** Antes de implementar, é preciso medir quanto do tempo de scan vai para a inferência e quanto vai para a decodificação. Essa medição cabe ao estudo de desempenho irmão desta pasta. Se a inferência for pequena, nenhuma das opções compensa.

Fatos-chave:

1. **A IA do VDF roda só em CPU nesta imagem.** O `SessionOptions` não recebe nenhum execution provider (`vdf/VDF.Core/AI/OnnxEmbedder.cs:327-331`). A biblioteca é o `onnxruntime` do Alpine (`img/Dockerfile:78-79`), carregada pelo patch `img/src/vdf/use-system-onnxruntime.patch:47-64`. O VDF é publicado para `linux-musl` (`img/src/vdf/build.sh:77`). O container já recebe a GPU (`img/docker-compose.yml:14,23-24`), mas não a usa. O FFmpeg da imagem também é compilado sem NVDEC (`img/src/ffmpeg/build.sh:41-48,100-120`).
2. **Os embeddings não ficam no `ScannedFiles.db`.** Ficam em dois sidecars binários: `UnionEmbeddings.db`, com magic `VDFAI002` (`vdf/VDF.Core/AI/UnionEmbeddingStore.cs:23-31,215,223-225`), e `DenseEmbeddings.db`, com magic `VDFAI003` (`vdf/VDF.Core/AI/DenseEmbeddingStore.cs:23-31,48,57-59`). Cada registro é validado só por caminho, tamanho e mtime. **Nenhum guarda modelo, revisão ou pré-processamento.** Vetores de outra origem, misturados ali, ficam indistinguíveis.
3. **O modelo e o pré-processamento são estes.** Uma imagem RGB24 é esticada para 224×224, sem preservar o aspecto e sem crop, com o bicubic do FFmpeg. Depois recebe a normalização ImageNet. O modelo é o DINOv2-small int8 (Xenova), fixado por SHA-256 `3afdc8bc…d917`. O vetor é o token CLS de 384 dimensões, normalizado L2 e quantizado em int8 com escala 127. Fontes: `vdf/VDF.Core/FFTools/FfmpegEngine.cs:650,904,1215`, `OnnxEmbedder.cs:310-377`, `AiComponents.cs:45-47` e `EmbeddingMath.cs:73-83`. Nenhum caminho de DINOv2 existente no servidor reproduz isso: o mais próximo usa DINOv2-**base** com o processador do HF (`ses/src/ai_server/preview_inference.py:36-37`, `fan_runtime.py:522-535`).
4. **O servidor está pronto para hospedar o novo job.** Já tem fila durável, um modelo de capability genérica, auto-registro de apps por chave (`ses/src/ai_server/api.py:2166-2193`), upload e staging de mídia, e `onnxruntime-gpu==1.23.2` (`ses/runtime_packs/onnx_py310/requirements.txt:7`). É a mesma versão que o VDF fixa (`vdf/VDF.Core/AI/AiComponents.cs:44`). Faltam três coisas: a capability, o registro do modelo e uma forma de entrada RGB24 crua.
5. **Cada job vira um subprocesso novo, que carrega o modelo** (`ses/docs/ARCHITECTURE.md:92-94`). O lote de 16 frames do VDF (`OnnxEmbedder.cs:311`) é pequeno demais para virar um job remoto. O cliente remoto precisa agregar centenas ou milhares de frames por job.
6. **O NVDEC do servidor foi medido mais lento que a CPU no sestower.** O caminho NVDEC pela API levou de 2,28× a 10,60× o tempo da referência em CPU, e a decisão foi manter CPU em produção (`ses/.scratch/app-independent-jobs/qualification/results-2026-11-28.md:72-79,161-169`). O NVDEC aceita só H.264 8-bit `yuv420p` (`ses/src/ai_server/video_sampling.py:399-402`). Isso enfraquece a opção (b).

## 2. O pipeline de IA do VDF 4.1.1

### 2.1 Componentes e onde a inferência roda

- **Ativação.** Duas opções ativam a IA: `UseAiMatching` (o passe "union", com limiar `AiPercent = 94`) e `EnableAiPartialDetection` (o passe denso, com `AiPartialHitPercent = 89`). Estão em `vdf/VDF.Core/Settings.cs:160-186`. O gate único é `NeedsAiComponents` (`Settings.cs:181-186`), que chama `AiComponents.EnsureReady()` (`vdf/VDF.Core/ScanEngine.cs:477-478,557-563`).
- **Runtime upstream.** O upstream baixa o ONNX Runtime 1.23.2 da Microsoft e o modelo verificado por hash (`AiComponents.cs:38-52,155-168,256-278`). Nesta imagem, o patch troca o runtime baixado por uma biblioteca do sistema (`use-system-onnxruntime.patch:26-34,50-64`) e baixa só o modelo (`:71-82`). O patch dispensa o marcador de versão 1.23.2. **A versão efetiva do ORT é a do pacote Alpine**, que esta pesquisa não verificou.
- **Execution provider.** Só CPU (`OnnxEmbedder.cs:327-331`). `IntraOpNumThreads` é `clamp(ProcessorCount/2, 1, 8)` (`:330`). Com o `cpuset` de 32 CPUs lógicas do container (`img/docker-compose.yml:13`), isso dá 8 threads. Supõe-se que o .NET respeite o cpuset **[externo, não verificado]**.
- **Serialização.** A inferência é serial nos dois passes. O passe union tem um único worker consumindo uma fila limitada a 256 (`vdf/VDF.Core/AI/EmbeddingPipeline.cs:36-59,86-118`). O passe denso compartilha uma sessão protegida por `lock` entre os workers paralelos de arquivo (`vdf/VDF.Core/ScanEngine_AiPartial.cs:78-79,130-134`).
- **Lote.** No máximo 16 frames por chamada (`OnnxEmbedder.cs:311`, `EmbeddingPipeline.cs:101`, `ScanEngine_AiPartial.cs:156`).
- **Falhas.** Uma falha de inferência põe o pipeline em modo "faulted". A fila é drenada e descartada, e a IA se abstém para os arquivos afetados, sem derrubar o scan (`EmbeddingPipeline.cs:36-45,127-137`).
- **Custo.** O tempo e a CPU gastos na inferência não foram medidos nesta pesquisa: ficam para o estudo de desempenho. O que o código mostra é o seguinte. A inferência disputa CPU com a decodificação (`OnnxEmbedder.cs:328-330`). No passe union, a decodificação do frame é compartilhada com a dos gray bytes, como descreve a seção 2.2. No passe denso há uma varredura de keyframes inteira, dedicada à IA (`FfmpegEngine.cs:1178-1220`).

### 2.2 Passe "union" (`UseAiMatching`)

- **Posições.** São `ThumbnailCount` posições por vídeo, com padrão 1 (`Settings.cs:86`), igualmente espaçadas e nunca no primeiro ou no último frame (`ScanEngine.cs:504-518`). A chave de cada posição, em segundos, é `duração × posição`. A duração é limitada por `MaxSamplingDurationSeconds` (`vdf/VDF.Core/FileEntry.cs:171-178`). Imagens usam a chave 0 (`ScanEngine.cs:2931-2945`).
- **Frame.** Vem da mesma decodificação dos gray bytes. No binding nativo, o `srcFrame` é convertido para RGB24 224×224 com bicubic, `bitExact: false`, e depois passa por `orientation.Apply` (`FfmpegEngine.cs:320-330,370-378`). No CLI de fallback, um `split` produz gray 32×32 e `scale=224:224:flags=bicubic,format=rgb24` (`FfmpegEngine.cs:862-915,1050-1106`). O RGB nunca recebe `-vf` do usuário, para manter o caminho nativo e o CLI iguais (`FfmpegEngine.cs:640-652`).
- **Backfill.** Uma entrada com gray bytes completos ainda entra no fluxo se faltar embedding e o arquivo existir (`ScanEngine.cs:1075-1086,1143-1148`).
- **Gravação.** O `EmbeddingPipeline` grava int8 no `UnionEmbeddingStore`. Os buffers voltam ao `FramePool` (`EmbeddingPipeline.cs:111-117`). O store é salvo ao fim da coleta, inclusive após cancelamento ou erro (`ScanEngine.cs:349-370`).

### 2.3 Passe denso (`EnableAiPartialDetection`)

- **Elegibilidade.** Vídeos com pelo menos 3 s que ainda não foram agrupados (`ScanEngine_AiPartial.cs:57-64`).
- **Intervalo.** `max(clamp(duração/60, 5, 15), duração/400)`, com no máximo 400 frames por arquivo (`ScanEngine_AiPartial.cs:28-38`).
- **Extração.** Sempre pelo CLI, numa única passada: `-skip_frame nokey` (só keyframes), `fps=1/intervalo:round=up,scale=224:224:flags=bicubic,format=rgb24` e saída rawvideo por pipe (`FfmpegEngine.cs:1178-1220`). O frame k representa aproximadamente k·intervalo segundos (`:1189-1191`). O wrapper da imagem acrescenta `-threads 1 -filter_threads 1` (`img/rootfs/usr/local/bin/ffmpeg:7`).
- **Filtro.** Frames escuros e frames idênticos ao anterior viram slots vazios, que mantêm o mapeamento entre índice e tempo (`vdf/VDF.Core/AI/DenseFrameFilter.cs:20-41`). Um frame é escuro quando pelo menos 80% dos pixels estão no limite de preto ou abaixo dele (`vdf/VDF.Core/Utils/GrayBytesUtils.cs:53-69`).
- **Cache.** Os registros são tudo ou nada. Uma falha fica memorizada para não ser decodificada de novo (`ScanEngine_AiPartial.cs:100-113,171-183`). Há checkpoint periódico e gravação final do sidecar (`:80-91,237-244`).

### 2.4 Entrada e saída do modelo

| Item | Valor | Fonte |
| --- | --- | --- |
| Arquivo | `dinov2-small-int8.onnx`, export quantizado `Xenova/dinov2-small`, Apache-2.0, SHA-256 `3afdc8bc63b50558d6e5770f5b799bb82455c2311183a2de43803f343a29d917` | `AiComponents.cs:45-51` |
| Resolução | 224×224, RGB24, com a imagem inteira esticada, sem crop e sem preservar o aspecto | `OnnxEmbedder.cs:310`, `FfmpegEngine.cs:650,1215` |
| Rotação | aplicada antes do embedding (`orientation.Apply` no caminho nativo) | `FfmpegEngine.cs:376-377,582` |
| Normalização | `(px − mean·255) / (std·255)`, com mean `0.485/0.456/0.406` e std `0.229/0.224/0.225`, em layout NCHW float32 | `OnnxEmbedder.cs:314-358` |
| Saída | `image_embeds`, senão `pooler_output`, senão o token CLS (índice 0) de `last_hidden_state` | `OnnxEmbedder.cs:333-337,363-366` |
| Dimensão | 384 | `EmbeddingMath.cs:72-73` |
| Normalização L2 | sim, com acumulação em double e ε `1e-12` | `OnnxEmbedder.cs:388-395` |
| Armazenamento | int8 `round(x·127)` com clamp em ±127. O erro de quantização na similaridade fica abaixo de 1% | `EmbeddingMath.cs:64-83` |

No `Dinov2Model` do HF, `pooler_output` é o CLS depois do layernorm. Por isso as duas saídas coincidem **[externo, não verificado]**. Também não foi verificado quais saídas o export da Xenova declara.

### 2.5 Comparação

- **Union.** Só é consultado quando a verificação clássica rejeita o par (`ScanEngine.cs:1517-1540`). Calcula a média dos cossenos nas posições em que os dois arquivos têm vetor e cujo frame cinza não é escuro. Exige pelo menos metade das posições, senão se abstém (`ScanEngine.cs:1461-1508`). Aceita o par quando a média é `≥ AiPercent/100`, com padrão 0,94 (`Settings.cs:170`).
- **Denso.** Usa um limiar de acerto de 0,89 e um pré-filtro sign-LSH pela distância de Hamming, com limite E+4,6σ (`EmbeddingMath.cs:126-160`). Exige pelo menos 4 acertos dentro de ±30 s da mediana do offset (`ScanEngine_AiPartial.cs:25-30,298-351`). Os comentários dizem que, em material real, cópias recodificadas ficam entre 0,89 e 0,95 (`:25-27`). Essa faixa é estreita: uma deriva numérica entre pipelines pode mudar veredictos perto dos limiares.
- **Cosseno.** É o produto escalar int8 dividido por 127², com clamp (`EmbeddingMath.cs:85-113`).

## 3. Ponto de integração no VDF

- **Construções diretas.** `OnnxEmbedder` é uma classe `internal sealed`, sem interface. É construída em dois lugares: `EmbeddingPipeline.cs:58` (passe union) e `ScanEngine_AiPartial.cs:78` (passe denso). Os dois só chamam `EmbedBatchQuantized(IReadOnlyList<byte[]>)` (`OnnxEmbedder.cs:380-386`).
- **Interface existente.** Já existe uma, `IEmbeddingFrameSink` (`EmbeddingPipeline.cs:20-34`). Ela separa o FFmpeg da inferência, mas só cobre o passe union. O passe denso chama o embedder diretamente.
- **Menor costura.** Introduzir `IFrameEmbedder { byte[][] EmbedBatchQuantized(IReadOnlyList<byte[]> rgb224); string SpaceId; int PreferredBatch; }` e uma fábrica, para escolher entre local e remoto. Isso troca as duas construções e o tipo de dois campos. Além disso, `MaxBatch` deixa de ser constante nos dois laços (`EmbeddingPipeline.cs:101`, `ScanEngine_AiPartial.cs:156`). No modo remoto, o `lock` do passe denso (`:133-134`) deixa de ser necessário.
- **Dados enviados.** Na opção (a), o VDF envia os bytes RGB24 224×224 que ele mesmo produziu: 150.528 bytes por frame (`vdf/VDF.Core/AI/FramePool.cs:181-194`). Assim o servidor recebe exatamente os pixels que a CPU local receberia, e a única diferença possível fica na numérica do modelo. Na opção (b), o VDF envia caminho e tempos, e o servidor decodifica. Os pixels então diferem por três motivos:
  - a seleção do frame: o servidor usa "primeiro frame apresentado em ou após" o tempo pedido (`ses/src/ai_server/video_parameters.py:66-75`), enquanto o passe denso do VDF usa só keyframes com `fps round=up`;
  - a cadeia de escala: o servidor faz `format=yuv420p,scale=W:H` sem flags explícitas e só então codifica em PNG (`ses/src/ai_server/video_sampling.py:670-686`);
  - a conversão de cor.
- **Compatibilidade bit a bit.** O vetor remoto só será idêntico ao local se três condições valerem ao mesmo tempo:
  - os pixels de entrada forem idênticos, o que só a opção (a) garante;
  - o arquivo ONNX for o mesmo, verificado pelo SHA-256;
  - o EP e a CPU forem os mesmos.

  Na GPU, a ordem das operações em float muda. Por isso o resultado deve ser tratado como "mesmo espaço, com tolerância qualificada", e não como bit-idêntico. A cobertura dos kernels int8 dinâmicos (DynamicQuantizeLinear/MatMulInteger) pelo CUDA EP **não foi verificada**: os nós sem kernel CUDA caem para a CPU.
- **Mistura nos sidecars.** Os sidecars não registram o espaço (fato 2). Há duas saídas, e a escolha é do usuário (seção 7):
  - (i) qualificar a tolerância e aceitar a mistura;
  - (ii) gravar um `SpaceId`, subindo o magic para `VDFAI004`/`VDFAI005` ou usando um arquivo `.space` ao lado, e invalidar os vetores de outro espaço.

## 4. O que o ses-ai-server oferece hoje

### 4.1 Implementado em código, em `main`

| Capability | Relevância para o VDF | Fonte |
| --- | --- | --- |
| `video.extract_frames` v1 | Extrai frames por intervalo ou por timestamps exatos, até 128 por job. Aceita `width`/`height` depois da autorrotação e saída PNG, JPEG ou WebP. Usa NVDEC estrito com `h264_cuvid`, e `allow_cpu_fallback` vem desligado por padrão. Recebe um único `video_path` compartilhado e devolve Frame IDs. **Não calcula embedding.** | `ses/src/ai_server/plugins/video.py:49-89`; `video_parameters.py:17,37-152`; `ses/docs/API.md:55-139` |
| `video.sample_and_tag` v1 | É o mesmo amostrador seguido de um **tagger** do conjunto WD14/ctbrec. Serve de padrão para um "sample-and-embed", mas devolve scores de tags. | `plugins/video.py:21-31,90-118`; `executors.py:871-944`; `API.md:312-346` |
| `image.tag` v1 | Recebe imagens ordenadas como `media_ids`, caminhos com fingerprints ou `frame_ids`. Tem até 20.000 itens, lote de 1 a 256, `cpu_only`, `completion_policy` e resultado em artefato. O modelo é sempre um **tagger**. | `ses/src/ai_server/plugins/image_tagging.py:157-253`; `executors.py:766-838` |
| `face.embed`, `face.detect`, `face.detect_embed`, `face.cluster_identities` | Embeddings faciais com `embedding_space` explícito, `face:{model}:{digest}:{geometria}:l2-float32-v1`. É o **precedente de nomenclatura e de amarração de espaço**, mas o modelo é facial. | `ses/src/ai_server/face_runtime.py:12-15`; `face_stages.py:179-193`; `executors.py:967,1085` |
| `preview.extract_features` (e `fan.preview_infer`) | Um vetor por imagem, na receita da Fan: DINOv2-**base** 768-d, mais YOLO-seg, recortes e geometria. Usa o `AutoImageProcessor` do HF (resize e crop), torch, e pooler ou CLS com normalização L2. **Espaço incompatível com o do VDF.** | `ses/src/ai_server/preview_inference.py:28-37`; `fan_runtime.py:1-7,522-535`; `plugins/fan_manager.py:405-432` |
| `job.compose` | Compõe capabilities em formatos fixos: temporal, preview e extração seguida de tagging. | `ses/src/ai_server/plugins/job_composition.py:296-317`; `composition_planner.py:10-12`; `GLOSSARY.md:101-115` |

Infraestrutura reaproveitável:

- **Identidade de app.** `POST /v1/auth/app/enroll` troca a chave de inscrição por uma source `app_<hex>` com grant revogável (`ses/src/ai_server/api.py:2166-2193`). O refresh faz rotação do grant (`API.md:965-976`). A ADR 0005 garante que uma source nova pode usar toda família de capability (`ses/docs/adr/0005-separate-callers-from-capabilities.md:3-5`). Não existe SDK em C#: o SDK é Python, em `ses/packages/ai_companion_sdk`.
- **Mídia.**
  - **Caminhos compartilhados.** O servidor só lê caminhos sob `AI_MEDIA_ROOTS`, com padrão `/mnt/user` (`ses/src/ai_server/config.py:514`). No sestower ele monta só `/mnt/user`, em modo somente leitura (`ses/unraid_template/my-ai-server.xml:30`, `ses/docker-compose.yml:25`). Já o VDF usa caminhos `/mnt/diskN` e `/mnt/cache` (`img/docker-compose.yml:31-34`). Caminhos diferentes exigem um mapeamento explícito em `/v1/path-mappings`: prefixos parecidos nunca implicam mapeamento (`API.md:593-606,1079-1085`).
  - **Upload.** Upload resumível endereçado por conteúdo e reserva de staging (`ai_api_endpoints.md:21-55,163-171`; `GLOSSARY.md:26-40`).
  - **Membros de ZIP.** A Fan já endereça membros de ZIP com SHA-256 por membro (`preview_inference.py:112-148`).
- **Execução.** Cada job é um subprocesso novo, que carrega o modelo e o descarrega ao sair (`ses/docs/ARCHITECTURE.md:92-94`). A admissão usa a RAM e a VRAM livres reais (`:77-91`). O runtime `onnx_py310` tem `onnxruntime-gpu==1.23.2` (`ses/runtime_packs/onnx_py310/requirements.txt:7`).
- **Ciclo de resultado.** Os resultados ficam em `GET /v1/jobs/{id}/result-items`. Depois de salvar, o cliente confirma com `POST /v1/jobs/{id}/result-consumed`, mandando `X-SES-Original-Server` quando o servidor usa PostgreSQL (`API.md:130-160`). Um replay idempotente devolve o job original (`ses/.scratch/app-independent-jobs/spec.md:48`).
- **Refatorações recentes.** As specs de admissão (`ses/.scratch/arch-job-intake/spec.md`) e de staging (`ses/.scratch/arch-media-staging/spec.md`) ainda dizem `ready-for-agent` no cabeçalho, mas o git registra a qualificação e o fechamento dos tickets (`24658641`, `ac4d99fc`). São refatorações internas que não mudam o contrato público.

### 4.2 Só planejado, em tickets ou pesquisa

- **K13, "Obter vetores compatíveis de imagem e texto".** Está `ready-for-agent` e não depende de nada. Pede operações independentes de embedding de imagem/região e de texto. O espaço fixa modelo, transformação, pooling, dimensão, normalização e tipo numérico, preserva timestamps, impede misturar revisões e diz que "um vetor visual DINOv2 só é intercambiável com referências no seu próprio espaço" (`ses/.scratch/catalogo-de-capacidades-ia/issues/13-embeddings-multimodais.md:1-16`). A pesquisa propõe os nomes `image.embed` e `text.embed` (`ses/.scratch/catalogo-de-capacidades-ia/research.md:56`). **Nada disso existe em `src/`:** `git grep 'image\.embed'` só encontra o `research.md`.
- **K33, "Buscar itens ou trechos semelhantes em uma galeria".** Está `ready-for-agent` e bloqueado por K13 (`issues/33-busca-e-similaridade.md:1-16`; `plano-de-implementacao.md:70`). Fala em métrica, top-k e recomposição de duplicatas por distância vetorial e pHash, mas não está implementado.
- **Composição de jobs** (`ses/.scratch/composicao-de-jobs/spec.md`). O cabeçalho diz `ready-for-agent`, mas o código já tem os formatos temporal, preview e extração seguida de tagging (`composition_planner.py:10-12`). Não existe o formato "extração seguida de embedding".

### 4.3 Alguma capability atual produz embeddings compatíveis com o VDF?

Não. A tabela mostra por quê:

| Requisito do VDF | O mais próximo hoje | Diferença |
| --- | --- | --- |
| DINOv2-small int8, SHA `3afdc8bc…` | DINOv2-base por revisão do HF (`preview_inference.py:36-37`) | modelo e dimensão diferentes (768 contra 384) |
| Imagem esticada para 224 com bicubic | `AutoImageProcessor` do HF (`fan_runtime.py:456,525`) | o HF redimensiona e corta; o VDF estica |
| Vetor solto, L2, por frame | vetor concatenado de uma receita, com global, pessoa e geometria (`fan_runtime.py:551-629`) | não é um embedding puro |
| Entrada RGB24 crua | PNG, JPEG ou WebP via Frame ID, mídia ou caminho | não há forma de entrada crua |

O `video.extract_frames` pode gerar o 224×224 (`video_parameters.py:88-95`). Mas a cadeia de escala não fixa `flags=bicubic` (`video_sampling.py:684`), e a seleção de frames é diferente da do passe denso.

## 5. Opções

| | (a) O VDF envia frames e recebe embeddings | (b) O VDF envia caminho e tempos; o servidor extrai e calcula | (c) O servidor calcula sozinho e o VDF só lê | (d) EP de GPU local no container do VDF |
| --- | --- | --- | --- | --- |
| **Mudanças no VDF** | Interface `IFrameEmbedder`, fábrica, `RemoteEmbedder` em C# (inscrição, refresh, upload, submit, polling, paginação, consumo), lote remoto grande e fallback local. Grava o espaço nos sidecars. Estimativa: patch de 600 a 900 linhas, mantido a cada release do upstream. | Fase nova depois da coleta (union) e troca da fase A do passe denso por jobs remotos. Traduz `/mnt/diskN` para `/mnt/user`. Imagens (fotos) continuam locais ou vão por (a). Patch igual ou maior que o de (a). | Importador do sidecar produzido pelo servidor e réplica das chaves de posição. Patch menor que (a), mas frágil. | `AppendExecutionProvider_CUDA` com fallback para CPU em `OnnxEmbedder`: cerca de 20 a 40 linhas. O build passa de `linux-musl` para `linux-x64` (`build.sh:77`). |
| **Mudanças no servidor** | Capability `image.embed`, provider do modelo fixado por SHA, entrada RGB24 e qualificação. | Tudo de (a), mais `video.sample_and_embed`, mais um modo de amostragem por keyframes e intervalo, mais `MAX_SAMPLES ≥ 400` para essa capability ou divisão em jobs (`video_parameters.py:17`). | Precisaria escrever o formato privado do VDF, o que contraria a ADR 0005 e `ARCHITECTURE.md:96-101`. | Nenhuma. |
| **Rede e volume** | Sobem 150.528 B por frame em bruto, comprimíveis com deflate. Descem 1.536 B por frame em float32. Passe denso: até cerca de 60 MB por arquivo de 400 frames. | Sobem algumas centenas de bytes por vídeo. Descem 1.536 B por frame. | Mínimo. | Nenhum. |
| **Latência e vazão frente à CPU local** | Há o custo de um subprocesso e da carga do modelo por job (`ARCHITECTURE.md:92-94`), que exige lotes grandes e 2 ou mais jobs em andamento. A decodificação continua local, mas já é compartilhada com os gray bytes no passe union. O ganho depende da fração do tempo gasta em inferência, ainda não medida. | Desloca a decodificação. Porém o NVDEC pela API foi de 2,28× a 10,60× mais lento que a CPU no sestower (`results-2026-11-28.md:72-79,161-169`), só aceita H.264 8-bit `yuv420p` (`video_sampling.py:399-402`) e faz seeks individuais por padrão (`adaptive-nvdec-extraction/spec.md:62-66`). No passe union, o VDF ainda decodificaria o frame para os gray bytes, ou seja, decodificaria duas vezes. | Depende de um agendador externo. | Sem rede nem fila. A GPU já está visível no container (`img/docker-compose.yml:14,23-24`). A VRAM fica fora da contabilidade do ses-ai-server, que só a enxerga como memória livre menor (`ARCHITECTURE.md:77-80`). |
| **Servidor fora do ar** | Fallback por circuito para o `OnnxEmbedder` local. Sem fallback, vale o comportamento "faulted" atual, em que a IA se abstém (`EmbeddingPipeline.cs:127-137`). | É preciso decodificar e inferir localmente, ou seja, manter o caminho atual inteiro como fallback. | A IA se abstém para o que falta. | Se o CUDA falhar ao iniciar, cai para o CPU EP. |
| **Compatibilidade com os vetores salvos** | Pixels idênticos. Só a numérica do EP difere, e a tolerância é qualificável. É a melhor das opções remotas. | Pixels diferentes (seleção, escala, cor): mesmo espaço do modelo, mas desvio maior. Exige reembedar tudo ou recalibrar. | Igual a (b), mais o risco de corrida: o VDF reescreve o arquivo inteiro ao salvar (`UnionEmbeddingStore.cs:305-341`). | Pixels idênticos e numérica de GPU: o mesmo caso de (a). |
| **Backend Windows (RTX 5090)** | Funciona por upload, sem caminhos compartilhados (`ses/README.md:166`). | Exige montar as mídias do sestower no Windows e mapear os caminhos. | — | — |
| **Valor genérico no servidor** | Alto: entrega a metade de imagem do K13. | Médio: conveniência de vídeo. | Nenhum. | Nenhum. |

Outros pontos da opção (d):

- **Base glibc.** A imagem usa Alpine em três estágios (`img/Dockerfile:24,34,47`), o FFmpeg é compilado em musl e o ORT vem do Alpine. O CUDA EP do ONNX Runtime exige glibc, CUDA 12 e cuDNN 9, e o pacote Alpine não traz CUDA **[externo, não verificado]**. Portanto (d) significa trocar para uma base glibc (Debian/Ubuntu), recompilar o FFmpeg nela e incluir as bibliotecas CUDA, que somam gigabytes **[externo, não verificado]**.
- **Variantes da baseimage.** Não foi verificado se a `jlesage/baseimage-gui` tem uma variante Debian equivalente à v4.15.3.

## 6. Contrato proposto para o novo job genérico

### 6.1 `image.embed` v1 (recomendado)

O nome segue a convenção `<domínio>.<verbo>` do servidor: `image.tag`, `face.embed`, `video.extract_frames`. Também coincide com a proposta do catálogo (`research.md:56`).

**Descritor.** Mesmo padrão de `image.tag` (`plugins/image_tagging.py:218-253`):

- `id="image.embed"`, `version="1"`, `runtime_id="onnx_py310"`, `source_ids=()` (genérico) e `kinds=("inference", "prepare")`.
- `models=("dinov2-small-int8",)` e `model_revisions={"dinov2-small-int8": "sha256:3afdc8bc63b50558d6e5770f5b799bb82455c2311183a2de43803f343a29d917"}`. O pedido aceita `model_revision`, como em `image.tag` (`API.md:315`).
- `OperationContract(scope="image_set", item_unit="images", maximum_items=20_000, micro_batch_unit="images", default_micro_batch_size=16, maximum_micro_batch_size=256, result_transport="artifact")`.
- `accepts_media_ids=True`, com o parâmetro `media_fingerprint_policy`.
- `composition`:
  - entrada: `frame_ids` com `FRAME_SAMPLES` incremental;
  - saída: `embeddings: CompositionPort("image_embeddings", 1, "many", item_key="sample_id")`.
- **Propriedades fixas por modelo, publicadas na descoberta e não configuráveis:** dimensão 384, pooling `cls` (via `pooler_output` ou CLS de `last_hidden_state`, como em `OnnxEmbedder.cs:333-337`), normalização `l2`, mean e std ImageNet, `input_side=224` e licença Apache-2.0.

**Parâmetros.** Pydantic com `extra="forbid"` e `strict=True`. Os defaults são editáveis em Settings → Generic job defaults (`API.md:118-121,1050`).

| Parâmetro | Tipo e domínio | Default | Semântica |
| --- | --- | --- | --- |
| `transform` | `"identity_rgb24"` \| `"stretch_bicubic"` \| `"shortest_edge_center_crop"` | `stretch_bicubic` | `identity_rgb24` exige uma entrada de exatamente 224×224 RGB24 e só aplica a normalização ImageNet. É o que o VDF usa. `stretch_bicubic` decodifica a imagem, aplica a orientação EXIF, converte para RGB e estica para 224 com bicubic, reproduzindo o VDF em imagens codificadas. `shortest_edge_center_crop` é a transformação padrão do HF, para outros callers. **O transform faz parte do espaço.** |
| `output_dtype` | `"float32"` \| `"int8_q127"` | `float32` | O VDF pede float32 e quantiza com o próprio `EmbeddingMath.QuantizeUnitVector`, o que garante o mesmo arredondamento. |
| `batch_size` | 1–256 | 16 | Tamanho do micro-lote de inferência. |
| `cpu_only` | bool | `false` | Força o CPU EP, que tem a numérica mais próxima do VDF local. |
| `completion_policy` | `"all_or_nothing"` \| `"collect_item_errors"` | `all_or_nothing` | Igual a `image.tag` (`image_tagging.py:173-176`). |
| `media_fingerprint_policy` | `"strict"` \| `"stable"` | `strict` | Igual a `image.tag` (`image_tagging.py:179-186`). |

**Entradas.** Exatamente uma das três formas:

1. `frame_ids`: de 1 a 20.000, distintos, do mesmo servidor e da mesma source, com `X-SES-Original-Server`. É a mesma regra de `image.tag` (`image_tagging.py:203-215,224-228`).
2. Caminhos compartilhados com fingerprints, na forma de `image.tag` (`tagger_inputs` em `image_tagging.py:198-200`).
3. **`media_ids` + `items`.** Esta é a forma nova, necessária para o VDF. O VDF.Core não tem codificador PNG: suas dependências são FFmpeg.AutoGen, MemoryPack, OnnxRuntime.Managed, Mono.Posix e System.Numerics.Tensors (`vdf/VDF.Core/VDF.Core.csproj`). Cada item tem:

   ```text
   items[i] = {
     item_id: str(1..200, único),
     media_index: int ≥ 0,
     storage_type: "loose" | "zip",
     member_name?: str,          # obrigatório para zip; mesma validação de ArchiveCandidate
     sha256: hex64,              # dos bytes do item ou do membro
     pixel_format: "encoded" | "rgb24",
     width?: int, height?: int   # obrigatórios para rgb24; tamanho = width*height*3
   }
   ```

   O endereçamento `loose`/`zip` + `member_name` + `media_index` copia o precedente de `Candidate`/`ArchiveCandidate` da Fan (`preview_inference.py:112-148`). O VDF monta um ZIP de membros `rgb24` com `System.IO.Compression` (BCL), sobe-o com `/v1/media/uploads` ou com uma reserva de staging, e envia o job com `media_ids=[id]`. As alternativas para o formato de entrega estão na seção 7.

**Resultado.** Artefato com paginação por `result-items`.

- Cabeçalho:

  ```text
  { schema_version: 1, model_id, model_revision,
    embedding_space: "image:dinov2-small-int8:<sha256>:<transform>-224-imagenet-v1:cls-l2-<dtype>-v1",
    dimension: 384, dtype, transform, pooling: "cls", normalization: "l2",
    execution_provider: "CUDAExecutionProvider" | "CPUExecutionProvider",
    onnxruntime_version, item_count, failed_count }
  ```

  A forma do `embedding_space` segue `face_embedding_space` (`face_stages.py:179-181`). O EP fica registrado à parte, porque a tolerância é qualificada para cada EP.
- Linhas na ordem de entrada:

  ```text
  { index, item_id | frame_id | path, sha256, ok: true,  vector: base64(LE) }
  { index, item_id | frame_id | path, sha256, ok: false, error: {code, message} }
  ```

  Códigos de erro: `image_decode_failed`, que já existe em `executors.py:910`, mais `invalid_dimensions` e `fingerprint_mismatch`.
- `frame_ids` vindos do vídeo também devolvem `requested_seconds`, `decoded_seconds` e o PTS (`API.md:123-134`).

**Amarração do modelo.**

- **Provider.** Um `ModelProvider` novo, por exemplo `ai_server.embedders`, em `MODEL_PROVIDERS` (`ses/src/ai_server/model_provisioning.py:94-160`). O armazenamento fica em `/ai_models/applications/ai_server`. O download é ligado ao SHA-256, com o espelho do VDF primeiro e o HF Xenova como alternativa (`AiComponents.cs:48-51`). O kind `prepare` baixa e verifica o arquivo.
- **Licença.** Registrar em `model_licenses.py`.
- **Replay.** O replay exato fixa revisão, transform e parâmetros efetivos (`app-independent-jobs/spec.md:48`). Um pedido com `model_revision` diferente da registrada é recusado.

**Encaixe no framework.**

- **Plugin.** Um módulo novo, `plugins/image_embedding.py`, registrado na tupla de `plugins/__init__.py:20-29`. O executor fica em `executors.py`, no molde de `execute_image_tags` (`:766-838`) com `ResultRowsWriter`.
- **Recursos.** O `ResourceRequest` é NVIDIA por padrão e CPU com `cpu_only`, como faz `pinned_tagger_resource`. A VRAM e a RAM serão calibradas pelo fluxo de VRAM existente (`ses/docs/VRAM_CALIBRATION_2026-10-08.md`).
- **Admissão e staging.** A admissão passa pelo módulo JobIntake (validadores de entrada e media binders). O staging passa pelo MediaStaging. Os dois já foram refatorados e qualificados.
- **NVDEC.** Não se aplica a `image.embed`.
- **Composição.** Só depois: um formato novo, "extração seguida de embedding", ao lado de "extração seguida de tagging" (`composition_planner.py:10-12`).

**Relação com os tickets.**

- **Implementa parte do K13.** Cobre a metade de imagem e registra o espaço DINOv2-small do VDF como primeiro modelo. Recomendo dividir o K13 em duas partes:
  - **K13a:** `image.embed` + o espaço `dinov2-small-int8` + a entrada `rgb24`, que este documento especifica;
  - **K13b:** `text.embed` + o espaço multimodal SigLIP2/OpenCLIP, que é o resto do K13.

  Os critérios do K13 continuam valendo: espaço fixado e proibição de misturar revisões.
- **Não depende do K33 nem o substitui.** O VDF compara localmente, pela média do union e pelo offset consistente do denso, e o servidor não deve assumir essa política (ADR 0005). O K33 continua bloqueado pelo K13 e pode reaproveitar o `embedding_space` do K13a.
- **Nenhum bloqueio externo.** Admissão, staging, upload e inscrição de app já existem.

### 6.2 `video.sample_and_embed` v1 (fase 2, opcional)

Só se a medição mostrar que a varredura de keyframes do passe denso domina o tempo de scan. O descritor seria um espelho de `video.sample_and_tag` (`plugins/video.py:90-118`): uma única entrada `video_path`, `ExtractFramesParameters` mais os parâmetros de `image.embed`, e recursos de embed somados a `VIDEO_DECODE_RESOURCES` (`video.py:34-46`). Seriam necessárias extensões no amostrador:

- Um modo `sampling_mode: "keyframe_interval"`, equivalente a `-skip_frame nokey` com `fps=1/intervalo:round=up` (`FfmpegEngine.cs:1206-1215`).
- Uma escala fixa `flags=bicubic` direto para `rgb24`.
- Um limite de amostras acima de 400 para essa capability, já que hoje `MAX_SAMPLES=128` (`video_parameters.py:17`).

Mesmo assim, os pixels não seriam idênticos aos do FFmpeg do VDF: o build, a conversão de cor e o caminho NVDEC diferem. Ou se aceita o reembed de todo o acervo, ou a tolerância precisa ser qualificada.

### 6.3 Lado VDF (para a spec)

1. **Costura.** `IFrameEmbedder` com uma fábrica, configurada por variáveis de ambiente do container, sem patch de interface gráfica. Por exemplo: `VDF_AI_SERVER_URL`, `VDF_AI_SERVER_ENROLLMENT_KEY` e `VDF_AI_SERVER_MODE=off|remote|remote-only`. O grant fica persistido em `/config`.
2. **Lotes remotos.** O passe union passa a agregar até `PreferredBatch` frames, na casa das centenas. O passe denso grava cada arquivo num ZIP temporário em streaming, preservando a correção de memória do #878, e submete um job por arquivo ou por grupo de arquivos. Ficam até 2 jobs em andamento.
3. **Idempotência.** `idempotency_key = sha256(model_revision ‖ transform ‖ sha256s ordenados)`.
4. **Confirmação.** Chamar `result-consumed` depois de `store.Put`.
5. **Fallback.** Erros de conexão, 503 ou timeout abrem um circuito que passa ao `OnnxEmbedder` local pelo resto do scan.
6. **Espaço nos sidecars.** Gravar o `SpaceId` ou não, conforme a decisão da seção 7.

### 6.4 Critérios de aceite sugeridos

- **Paridade.** Num corpus do acervo real com escuros, rotacionados, HEVC/AV1 e 10-bit, o cosseno entre o vetor local em CPU e o remoto deve ficar acima de um limiar ≥ X por frame, para cada EP. Num conjunto rotulado de pares, os veredictos nos limiares de 94% e 89% devem coincidir.
- **Resultado.** Ordem e falhas por item preservadas. Replay idempotente devolvendo o mesmo job. `cpu_only` reprodutível.
- **Medição no sestower (RTX 3080).** Frames por segundo e CPU do host contra a CPU local no mesmo corpus, com o custo do subprocesso e do upload incluído. Repetir no Windows (RTX 5090), por upload.
- **Rede.** Confirmar que o container do VDF alcança o `ai-server` em `192.168.0.224`, na rede `ses-ai` (`my-ai-server.xml:23`). Redes personalizadas do Unraid com IP próprio podem isolar o host ou a bridge padrão **[não verificado]**.

## 7. Decisões em aberto (só o usuário decide)

1. **Medir antes de implementar.** O ganho depende da fração do scan gasta em inferência, que o estudo irmão vai medir. Se for baixa, nada de servidor?
2. **(a) ou (d).** Integrar ao servidor pela opção (a), que também dá valor genérico pelo K13a e funciona no Windows? Ou rodar CUDA local pela opção (d), que pede menos código no VDF mas exige migrar a imagem para glibc e adicionar CUDA?
3. **Mistura nos sidecars.** Aceitar a mistura de vetores locais e remotos dentro de uma tolerância qualificada? Ou gravar o espaço e reembedar ao trocar de backend? E qual será o limiar X de paridade?
4. **Modelo no servidor.** Manter o int8 idêntico ao do VDF (compatível, mas a cobertura dos kernels int8 no CUDA EP não foi verificada)? Ou usar fp32/fp16 do mesmo DINOv2-small, que gera um espaço novo e exige reembedar e recalibrar 94/89?
5. **Formato de entrega dos frames.** ZIP de membros `rgb24` (proposto)? Um único pacote cru com offsets? Ou PNG, o que exigiria um codificador no VDF ou o FFmpeg emitindo PNG?
6. **Fallback.** Remoto com fallback local, ou modo `remote-only`, em que a IA se abstém se o servidor cair?
7. **Fase 2.** Fazer `video.sample_and_embed` com o modo `keyframe_interval`?
8. **Tickets.** Dividir o K13 em K13a e K13b no tracker do ses-ai-server e escrever a spec do K13a a partir da seção 6?
9. **Caminhos.** Só relevante para (b): mapear `/mnt/diskN` e `/mnt/cache` para `/mnt/user` no servidor, ou traduzir os caminhos no VDF?

## 8. Fontes

**VDF 4.1.1 upstream**, em `C:/Users/saulo/AppData/Local/Temp/claude/s/975497634434/scratchpad/vdf-src-4.1.1/`, dado baixado e não confiável, só lido:

- `VDF.Core/AI/AiComponents.cs`
- `VDF.Core/AI/OnnxEmbedder.cs`
- `VDF.Core/AI/EmbeddingPipeline.cs`
- `VDF.Core/AI/FramePool.cs`
- `VDF.Core/AI/DenseFrameFilter.cs`
- `VDF.Core/AI/EmbeddingMath.cs`
- `VDF.Core/AI/DenseEmbeddingStore.cs`
- `VDF.Core/AI/UnionEmbeddingStore.cs`
- `VDF.Core/ScanEngine_AiPartial.cs`
- `VDF.Core/ScanEngine.cs` (349-370, 477-478, 504-518, 545-563, 1060-1166, 1408-1540, 1679-1698, 2931-3033)
- `VDF.Core/FFTools/FfmpegEngine.cs` (238-256, 300-378, 640-652, 850-915, 1007-1110, 1178-1220)
- `VDF.Core/FileEntry.cs:171-178`
- `VDF.Core/Utils/GrayBytesUtils.cs:53-69`
- `VDF.Core/Settings.cs:80-90,158-186`
- `VDF.Core/VDF.Core.csproj`

**Imagem do usuário**, em `g:/scripts/custom_dockers/docker-video-duplicate-finder/`, commit `97f8206`:

- `Dockerfile`
- `docker-compose.yml`
- `src/vdf/use-system-onnxruntime.patch`
- `src/vdf/build.sh:53-55,70-80`
- `src/ffmpeg/build.sh:41-48,100-120`
- `rootfs/usr/local/bin/ffmpeg`
- `rootfs/defaults/Settings.json`

**ses-ai-server**, em `g:/scripts/custom_dockers/ses_ai_server/`, commit `db878076`:

- Documentação de raiz e de arquitetura:
  - `GLOSSARY.md`
  - `ai_api_endpoints.md`
  - `docs/API.md`
  - `docs/ARCHITECTURE.md`
  - `docs/MODEL_PROVISIONING.md`
  - `docs/adr/0005-separate-callers-from-capabilities.md`
- Código:
  - `src/ai_server/plugins/{__init__,video,image_tagging,job_composition,fan_manager,sources}.py`
  - `src/ai_server/{video_parameters,video_sampling,executors,preview_inference,fan_runtime,face_runtime,face_stages,model_provisioning,composition_planner,config,api}.py`
  - `runtime_packs/onnx_py310/requirements.txt`
  - `model_manifests/builtin.json`
- Deploy:
  - `unraid_template/my-ai-server.xml`
  - `docker-compose.yml`
- Specs e tickets:
  - `.scratch/app-independent-jobs/spec.md`
  - `.scratch/app-independent-jobs/qualification/results-2026-11-28.md`
  - `.scratch/adaptive-nvdec-extraction/spec.md`
  - `.scratch/catalogo-de-capacidades-ia/{spec.md,plano-de-implementacao.md,research.md,issues/13-embeddings-multimodais.md,issues/33-busca-e-similaridade.md}`
  - `.scratch/arch-job-intake/spec.md`
  - `.scratch/arch-media-staging/spec.md`
  - `.scratch/composicao-de-jobs/spec.md`
- Git: `git log` (commits `db878076`, `24658641`, `ac4d99fc`, `08690f64`) e `git grep 'image\.embed'`.
