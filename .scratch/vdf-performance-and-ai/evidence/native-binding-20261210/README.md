# Binding nativo contra modo processo: amostras do VDF (10/12/2026)

Teste feito no sestower das 08h46 às 09h17 (GMT-3) pela sessão de agente "CPU do sestower", que relatou o resultado a este repositório. O registro completo está só na transcrição dessa sessão (id `d3a64c05`, resultado às 09h17 e controle às 09h53). A cópia de trabalho no servidor ficava em RAM e não existe mais, então repetir o teste exige rodar de novo.

## Como rodou

- [`run.sh`](run.sh): imagem `jlesage/video-duplicate-finder:latest` com `vdf-cli` compilado do VDF v4.1.1 (o mesmo Core do GUI), cpuset `16-31,48-63`, `--cpu-shares 256`. Cada modo grava num banco próprio, que depois é exportado com `vdf-cli db export`.
- [`settings.json`](settings.json): as opções de produção (20 amostras, `Percent` 99, pHash combinado com gray, `IgnoreBlackPixels`).
- Entrada: os 43 vídeos de uma pasta de canal do disk1, montada só para leitura.
- O modo nativo rodou com `--native-ffmpeg --parallelism 4` e terminou com rc 0 em 1.801 s, com o host carregado.
- [`compare.py`](compare.py) casa as entradas pelo nome do arquivo e compara os grayBytes e os pHashes de cada amostra.

## Resultado

```text
[native-vs-process] files in both: 43; both with 20 samples: 35
[native-vs-process] identical gray samples: 0/35; identical pHashes: 0/35
[native-vs-process] full only in reference: 5; full only in candidate: 0
```

- Diferença absoluta média por pixel (gray 32×32, 0 a 255), por arquivo: máximo por amostra de 12,05 a 16,46, média de 6,38 a 8,99.
- Todos os arquivos tiveram as mesmas posições nos dois modos. A diferença está nos pixels, não nos tempos amostrados.
- Hipótese não verificada no código: o caminho nativo chama o swscale direto com bicubic, e o modo processo passa pelo filtro `scale` do ffmpeg.

## Controle: wrapper `-threads 1 -filter_threads 1` (09h53, os mesmos 43 arquivos)

```text
[threads1-vs-live-gui] identical gray samples: 37/37; identical pHashes: 37/37
[threads1-vs-cli-process] identical gray samples: 40/40; identical pHashes: 40/40
```

O modo processo com o wrapper reproduz exatamente o banco do GUI; o binding nativo não reproduz nenhuma amostra. Com o requisito de resultado idêntico, o binding nativo foi rejeitado.
