# Desempenho do scan e adoção da IA do ses-ai-server

Status: em andamento. Decisões tomadas com o usuário em 2026-12-10 (GMT-3). As pesquisas que embasam este plano estão nesta pasta:

- [research-scan-compare.md](research-scan-compare.md): desempenho do scan e da comparação no sestower;
- [research-ai-server-integration.md](research-ai-server-integration.md): integração da IA do VDF ao ses-ai-server.

Os termos seguem o [GLOSSARY.md](../../GLOSSARY.md) deste repositório.

## Objetivo

1. Encurtar a **passada inicial** da biblioteca `siterip/youtube` (cerca de 30,8 mil vídeos nos 19 discos do array) no sestower, sem mudar quais duplicatas são encontradas.
2. Levar toda a IA do VDF (**comparação por vídeo inteiro** e **detecção parcial**) para o ses-ai-server, com o modelo selecionável entre **modelos compatíveis**.

## Decisões

| Tema | Decisão |
| --- | --- |
| Alvo | A passada inicial, não os rescans. |
| Fidelidade | Só otimizações que não mudam os resultados: 20 amostras, posição exata e `Percent` 99 ficam como estão. |
| Prioridade de CPU | `cpu_shares` 256, nice 19 e cpuset `16-31,48-63` ficam. A passada inicial roda em janela ociosa. |
| Classe de drive | Os cinco discos com mais arquivos (disk8, 13, 17, 18, 19) continuam marcados SSD de propósito. É a única alavanca por disco do VDF. |
| Paralelismo | `MaxDegreeOfParallelism` 15, ou seja, 3 arquivos simultâneos em cada um desses cinco discos e 1 nos demais (30 no total, para 32 CPUs). |
| Cache | `/mnt/cache` saiu dos includes e dos overrides: o Mover leva os arquivos dele para o array. |
| Miniaturas de preview | Continuam ligadas. |
| VDF.CLI | Só depois de medir o efeito das mudanças acima no GUI. |
| IA na passada inicial | Ainda não. Consequência aceita: ao ligar a IA depois, o VDF decodifica de novo as amostras de cada arquivo para gerar os vetores. |
| IA no servidor | Pela capability genérica `image.embed` do ses-ai-server, com o VDF enviando os frames RGB24 que já decodifica. Sem job agrupado de amostragem e embedding. |
| Modelos | Selecionáveis. O padrão é o `dinov2-small-int8` idêntico ao do VDF. Depois entram `dinov2-small-fp16` e `dinov2-base-fp16`, cada um com o seu espaço de embedding. |
| Limiares | São do VDF, calibrados por modelo. O servidor não publica limiares. |
| Paridade | Vetores do servidor com cosseno de pelo menos 0,995 em relação aos locais e veredictos idênticos a 94% e 89%. Dentro disso, o VDF mistura vetores locais e remotos sem reembedar. |

## Feito em 2026-12-10

- **Sestower, `Settings.json` do VDF** (container parado): `MaxDegreeOfParallelism` de 10 para 15, `/mnt/cache/siterip/youtube` fora dos includes e `/mnt/cache` fora dos overrides. Cópia de reversão em `/mnt/hdd_cache/temp_archive/VideoDuplicateFinder/parallelism-settings-20261210/Settings.json` (SHA-256 `d26547a60fe86d7ac7f25ad82c1a6ec872fa483ee4f002bbe7fed0582d51b185`), registrada no README do `temp_archive`.
- **Este repositório:** o workflow de CI herdado só roda no repositório de jlesage; o comentário do cpuset e o `vcs-url` foram corrigidos; o compose não cita mais o cache.
- **ses-ai-server:** spec e tickets em `ses_ai_server/.scratch/image-embed/` (commit `86e1e662`, local). A sessão do ses-ai-server revisou o contrato e a divisão.

## Próximos passos neste repositório

### 1. Medir o paralelismo novo

Na próxima passada inicial, com o container iniciado à mão:

- conferir no log as linhas `Drive '…': N file(s), concurrency X`: 3 nos cinco discos marcados SSD e 1 nos demais;
- acompanhar `iostat -x 5` nos discos do array: `%util` perto de 100% com `await` alto nos discos com 3 leituras indica seeks demais, e aí volta-se a 2 (`MaxDegreeOfParallelism` 10);
- registrar quanto tempo os cinco discos grandes levam em relação aos demais.

Parar o container com `docker stop -t 60` ou mais, para que os arquivos em processamento não caiam em quarentena falsa.

### 2. A/B do binding nativo do FFmpeg (precisa de aprovação para rodar)

- Patch: timeout do decodificador nativo de 15 s para 120 s, como o `ffmpeg-timeout.patch` faz no modo processo.
- Cópia de trabalho do `/config` em `/mnt/data/temp_appdata/VideoDuplicateFinder/native-ab-<data>/` e container temporário com outro nome, lendo as mídias só para leitura.
- Cerca de 200 arquivos variados (1080p, 4K, HEVC, AV1, 10-bit, rotacionados), amostrados nos dois modos.
- Critério para ligar `UseNativeFfmpegBinding`: os mesmos grupos de duplicatas a 99% e um relatório da diferença de graybytes por amostra.
- No mesmo lote, medir o custo da IA local (vídeo inteiro ligado e desligado), para estimar o ganho de levá-la ao servidor.
- No fim, a cópia de trabalho vai para `temp_archive` ou é apagada.

### 3. Adotar o `image.embed` (depois dos tickets 01, 02 e 04 do servidor)

Escrever spec e tickets aqui quando o servidor tiver o `image.embed` com entrada RGB24 e a paridade qualificada. Estes pontos já estão decididos ou ficaram para aquele momento:

- **Costura no VDF:** uma interface de embedder no lugar das duas construções diretas do `OnnxEmbedder` (pipeline da comparação por vídeo inteiro e detecção parcial), com uma implementação local e outra remota.
- **Cliente remoto:** inscrição da app, upload do ZIP de frames RGB24, submissão, leitura dos `result-items` e consumption confirmation; lotes de centenas ou milhares de frames; até 2 jobs em andamento.
- **Configuração:** por variáveis de ambiente do container (URL, chave de inscrição, modo, modelo), sem patch de interface gráfica; o grant fica em `/config`.
- **Espaço nos sidecars:** com modelos selecionáveis, o VDF precisa gravar o espaço de embedding em `UnionEmbeddings.db` e `DenseEmbeddings.db` e reembedar ao trocar de modelo. Os limiares calibrados ficam junto do espaço.
- **Fallback:** decidir entre fallback local e modo só remoto.
- **Ligar a IA:** primeiro a comparação por vídeo inteiro; a detecção parcial depois.

### 4. VDF.CLI headless

Reavaliar depois do passo 1. Exige publicar o `VDF.CLI` na imagem e passar explicitamente as opções que o CLI sobrescreve (por exemplo `--parallelism` e `--percent`), porque ele lê outro formato de settings.

## Fora do escopo

- NVDEC e ONNX Runtime na GPU dentro deste container: exigiriam trocar Alpine/musl por glibc, e o NVDEC mediu mais lento que a CPU no sestower para amostras esparsas.
- Reduzir amostras, amostrar no keyframe ou mudar o `Percent`.
