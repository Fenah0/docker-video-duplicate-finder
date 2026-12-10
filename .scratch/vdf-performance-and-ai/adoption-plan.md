# Desempenho do scan e adoção da IA do ses-ai-server

Status: em andamento. Decisões tomadas com o usuário em 2026-12-10 (GMT-3). As pesquisas que embasam este plano estão nesta pasta:

- [research-scan-compare.md](research-scan-compare.md): desempenho do scan e da comparação no sestower;
- [research-ai-server-integration.md](research-ai-server-integration.md): integração da IA do VDF ao ses-ai-server;
- [research-native-vs-process-samples.md](research-native-vs-process-samples.md): por que o binding nativo gera amostras diferentes do modo processo.

Os termos seguem o [GLOSSARY.md](../../GLOSSARY.md) deste repositório.

## Objetivo

1. Encurtar a **passada inicial** da biblioteca `siterip/youtube` (cerca de 30,8 mil vídeos nos 19 discos do array) no sestower, sem mudar quais duplicatas são encontradas.
2. Levar toda a IA do VDF (**comparação por vídeo inteiro** e **detecção parcial**) para o ses-ai-server, com o modelo selecionável entre **modelos compatíveis**.

## Decisões

| Tema | Decisão |
| --- | --- |
| Alvo | A passada inicial, não os rescans. |
| Fidelidade | Só otimizações que não mudam os resultados. Ficam como o usuário configurou, porque mudá-las muda os resultados: 20 amostras na posição exata, `Percent` 99, `PercentDurationDifference` 20, pHash combinado com gray a 60% das amostras, `IgnoreBlackPixels` e `ExcludeHardLinks` ligados, `IncludeImages`, `UseAiMatching` e `CustomFFArguments` desligados ou vazios. |
| FFmpeg na imagem | Cada chamada roda com uma thread pelo wrapper `rootfs/usr/local/bin/ffmpeg` (`-threads 1 -filter_threads 1`). Com o threading padrão, cerca de 45 chamadas abriam cerca de 1.600 threads e a carga do host chegou a 394; com uma thread o scan ficou cerca de 6 vezes mais rápido, com amostras idênticas. O timeout de amostragem subiu de 15 s para 120 s (`src/vdf/ffmpeg-timeout.patch`): uma amostra de vídeo 4K AV1/VP9 a 60 fps custa cerca de 12 s de CPU, e as falhas caíram de cerca de 160 para cerca de 3 a cada 5 minutos. O timeout só decide se a chamada termina, não o que ela produz. Sem aceleração por hardware (`HardwareAccelerationMode` 0). |
| Includes | Apontam direto para `/mnt/disk1` a `/mnt/disk19` (`siterip/youtube`), não para `/mnt/user`, para tirar a carga do shfs. No teste de troca de caminho, as 33 entradas existentes casaram nos caminhos novos com amostras idênticas e sem reamostragem. |
| Prioridade de CPU | `cpu_shares` 256, nice 19 e cpuset `16-31,48-63` ficam. A passada inicial roda em janela ociosa. |
| Classe de drive | Os cinco discos com mais arquivos (disk8, 13, 17, 18, 19) continuam marcados SSD de propósito. É a única alavanca por disco do VDF. |
| Paralelismo | `MaxDegreeOfParallelism` 10 e `HddMaxDegreeOfParallelism` 1: 2 arquivos simultâneos em cada um desses cinco discos e 1 nos outros 14 (24 no total). O gargalo é a CPU, não o disco: os discos do array ficaram abaixo de 20% de uso, e com cerca de 30 ffmpeg simultâneos cada um recebia menos de um core. O valor 15 (29 workers), aplicado e revertido no mesmo dia, ficaria nessa faixa. |
| Binding nativo do FFmpeg | Rejeitado: em 43 arquivos, 0 de 35 tiveram amostras idênticas às do caminho CLI, e o requisito é resultado idêntico. O modo processo com o wrapper `-threads 1 -filter_threads 1` reproduz o banco do GUI byte a byte e continua ([evidência](evidence/native-binding-20261210/README.md)). A causa foi achada ([pesquisa](research-native-vs-process-samples.md)): o filtro `scale` do modo processo aplica a matriz de cor do frame, que o nativo ignora, e o ffmpeg CLI soma o `start_time` do contêiner. Além disso, o timeout nativo de 15 s, combinado com a classificação de erro, descarta arquivos inteiros como corrompidos. Adotar o modo nativo exigiria quatro patches no VDF: `sws_scale_frame()` com as etiquetas de cor, `start_time` com `best_effort_timestamp`, o timeout e a classificação. |
| Cache | `/mnt/cache` saiu dos includes e dos overrides: o Mover leva os arquivos dele para o array. |
| Miniaturas de preview | Continuam ligadas. |
| VDF.CLI | Só depois de medir o efeito das mudanças acima no GUI. |
| IA na passada inicial | Ainda não. Consequência aceita: ao ligar a IA depois, o VDF decodifica de novo as amostras de cada arquivo para gerar os vetores. |
| IA no servidor | Pela capability genérica `image.embed` do ses-ai-server, com o VDF enviando os frames RGB24 que já decodifica. Sem job agrupado de amostragem e embedding. |
| Modelos | Selecionáveis. O padrão é o `dinov2-small-int8` idêntico ao do VDF. Depois entram `dinov2-small-fp16` e `dinov2-base-fp16`, cada um com o seu espaço de embedding. |
| Limiares | São do VDF, calibrados por modelo. O servidor não publica limiares. |
| Paridade | Vetores do servidor com cosseno de pelo menos 0,995 em relação aos locais e veredictos idênticos a 94% e 89%. Dentro disso, o VDF mistura vetores locais e remotos sem reembedar. |

## Feito em 2026-12-10

- **Sestower, `Settings.json` do VDF** (container parado): `/mnt/cache/siterip/youtube` saiu dos includes e `/mnt/cache` dos overrides. `MaxDegreeOfParallelism` foi a 15 às 15h25 e voltou a 10 às 17h00. Cópia de reversão em `/mnt/hdd_cache/temp_archive/VideoDuplicateFinder/parallelism-settings-20261210/Settings.json` (SHA-256 `d26547a60fe86d7ac7f25ad82c1a6ec872fa483ee4f002bbe7fed0582d51b185`), registrada no README do `temp_archive`.
- **Este repositório:** o workflow de CI herdado só roda no repositório de jlesage; o comentário do cpuset e o `vcs-url` foram corrigidos; o compose não cita mais o cache.
- **ses-ai-server:** spec e tickets em `ses_ai_server/.scratch/image-embed/` (commit `86e1e662`, publicado no remoto `sestower`). A sessão do ses-ai-server revisou o contrato e a divisão.
- **A/B do binding nativo, encerrado:** das 15h55 às 17h19 rodou só a rodada em modo processo, parcial, sobre 191 arquivos AV1/VP9. Foi encerrado quando outra sessão confirmou que o binding nativo já tinha sido rejeitado por gerar amostras diferentes. Scripts e logs em `/mnt/hdd_cache/temp_archive/VideoDuplicateFinder/native-ab-20261210/`. O patch do timeout nativo ficou só na branch `native-binding-ab`, sem merge.

## Próximos passos neste repositório

### 1. Terminar a passada inicial pelo GUI

A passada inicial parou às 13h58 em 7.874 de 55.481 entradas, cerca de 2.700 por hora com 24 workers. O resto da `siterip/youtube` é amostrado pelo GUI, iniciado à mão numa janela ociosa. Parar o container com `docker stop -t 60` ou mais, para que os arquivos em processamento não caiam em quarentena falsa. Os arquivos cuja amostragem falhou só são refeitos numa varredura com `AlwaysRetryFailedSampling` ligado.

Depois que o GUI mostrar os resultados, mover `/mnt/data/temp_appdata/VideoDuplicateFinder/cli-scan-20261210/` e `image-build-20261210/` para o `temp_archive`.

### 2. Antes de ligar a IA ou incluir imagens

O wrapper `rootfs/usr/local/bin/ffmpeg` limita `-threads` e `-filter_threads`, mas as duas chamadas do VDF com `-filter_complex` (a extração de gray e RGB 224 para a IA e o ramo HEIF em mosaico) seguem `-filter_complex_threads`. Antes de ligar a IA ou incluir imagens: acrescentar `-filter_complex_threads 1` ao wrapper, reconstruir a imagem, conferir que as amostras continuam idênticas byte a byte e trocar o container.

Antes de atualizar o FFmpeg da imagem, repetir o mesmo controle de amostras idênticas. As amostras do modo processo dependem do caminho de cor do filtro `scale` no FFmpeg 8.0, e outra versão pode mudar os bytes de todo o banco ([pesquisa, seção 6](research-native-vs-process-samples.md#6-o-que-fica-sem-prova)).

O ffprobe ainda usa o timeout de 15 s do upstream (`FFProbeEngine.cs`). O scan não registrou falhas de ffprobe, mas o limite pode estourar com o host muito disputado. Se aparecerem falhas de ffprobe, aumentar esse timeout com um patch como o do ffmpeg.

### 3. Adotar o `image.embed` (depois dos tickets 01, 02 e 04 do servidor)

O custo da IA local em CPU, que o A/B mediria, passa a ser medido no ticket 04 do servidor, ao lado da vazão do servidor.

Escrever spec e tickets aqui quando o servidor tiver o `image.embed` com entrada RGB24 e a paridade qualificada. Estes pontos já estão decididos ou ficaram para aquele momento:

- **Costura no VDF:** uma interface de embedder no lugar das duas construções diretas do `OnnxEmbedder` (pipeline da comparação por vídeo inteiro e detecção parcial), com uma implementação local e outra remota.
- **Cliente remoto:** inscrição da app, upload do ZIP de frames RGB24, submissão, leitura dos `result-items` e consumption confirmation; lotes de centenas ou milhares de frames; até 2 jobs em andamento.
- **Configuração:** por variáveis de ambiente do container (URL, chave de inscrição, modo, modelo), sem patch de interface gráfica; o grant fica em `/config`.
- **Espaço nos sidecars:** com modelos selecionáveis, o VDF precisa gravar o espaço de embedding em `UnionEmbeddings.db` e `DenseEmbeddings.db` e reembedar ao trocar de modelo. Os limiares calibrados ficam junto do espaço.
- **Fallback:** decidir entre fallback local e modo só remoto.
- **Ligar a IA:** primeiro a comparação por vídeo inteiro; a detecção parcial depois.

### 4. VDF.CLI headless

Reavaliar depois do passo 1. Hoje o `vdf-cli` é compilado à parte (`cli-scan-20261210/README.md` no sestower), porque a imagem só publica o GUI. Ele lê outro formato de settings, e as opções com padrão (`--parallelism 1`, `--percent 96`, flags booleanas) sobrescrevem o `--settings`, então todas são passadas explicitamente. Nunca rodar o CLI contra o mesmo `/config` com o GUI no ar.

## Fora do escopo

- NVDEC e ONNX Runtime na GPU dentro deste container: exigiriam trocar Alpine/musl por glibc, e o NVDEC mediu mais lento que a CPU no sestower para amostras esparsas.
- Reduzir amostras, amostrar no keyframe ou mudar o `Percent`.
