<a id="42d38664-0001"></a>

<a id="test-harness----architecture"></a>

<a id="infraestrutura-de-testes----arquitetura"></a>

# Arquitetura da infraestrutura de testes

Os scripts do operador ficam em `operate/`. A infraestrutura de testes fica em `framework/runner/`.
Consulte [Arquitetura do Yuruna](../architecture.md) para conhecer a estrutura do framework.
Veja os procedimentos do operador em [Executor de testes do Yuruna](../../operate/README.md).

<a id="42d38664-0002"></a>

<a id="entry-points"></a>

## Pontos de entrada

| Script | Finalidade |
|--------|------------|
| `Start-RunnerConsole.ps1` | Inicia o executor de testes em um processo separado neste console. |
| `Start-TestRunner.ps1`                             | Laço contínuo de testes (o executor usado no dia a dia) |
| `New-LocalTestUser.ps1`                            | Criar um usuário local do sistema operacional (Windows / macOS / Ubuntu), opcionalmente com senha e direitos de administrador da máquina, e registrá-lo no `users.yml` da autenticação padrão |
| `Remove-TestVM.ps1`                           | Eliminar VMs de teste e os artefatos de cada VM |
| `service/Repair-CachingProxyForwarder.ps1`  | macOS/UTM: verificar se a VM de cache está acessível na LAN e atualizar o arquivo de estado `yuruna-caching-proxy-service` |
| `service/Start-CacheVM.ps1` / `service/Stop-CacheVM.ps1` | Expor a VM do Squid a clientes remotos |
| `service/Start-HostService.ps1` / `service/Stop-HostService.ps1` | Interface HTTP de status em processo independente |
| `Test-CachingProxy.ps1`                            | Verificação prévia de um cache local ou remoto |
| `Test-RunnerConfig.ps1`                                  | Validar `test.config.yml` + envio opcional de notificação |
| `Invoke-ProjectCycle.ps1` | Executa um ciclo. O executor interno substitui `data/work/project/` por um novo clone. |
| `Debug-TestSequence.ps1`                                 | Auxiliar de desenvolvimento: uma única sequência, com qualquer etapa inicial ou final |
| `check/Invoke-TesseractOcrProbe.ps1`                      | Verificação de OCR com Tesseract (código aberto; independente de WinRT) |
| `check/Invoke-WinRtOcrProbe.ps1`                          | Verificação de OCR com WinRT -- também demonstra o problema de "acesso fechado" do pwsh moderno |

Os caminhos da tabela começam em `operate/`. Os sete scripts desse diretório
incluem `Start-RunnerConsole.ps1`. Os subdiretórios agrupam operações relacionadas.

- `operate/lab/` contém os comandos de configuração do laboratório, armazenamento local e registro de tokens.
  Também contém os comandos de reparo do hospedeiro e das credenciais de reparo remoto.
- `operate/pool/` contém os comandos de administração e exemplos de configuração de grupos.
- `operate/service/` contém os scripts das VMs de serviço, dos serviços locais e do proxy de cache.
- `operate/check/` contém verificações independentes.

Os scripts usam os módulos internos de `framework/runner/modules/`.
O script `framework/tools/Test-AsciiNoBom.ps1` testa a codificação dos arquivos do repositório.

**Código de inicialização compartilhado.** `Initialize-YurunaEntryPoint`, em
`framework/runner/modules/Test.Prelude.psm1`, retorna `$TestRoot`, `$RepoRoot`,
`$ModulesDir`, `$SequencesDir`, `$StatusDir` e `$ConfigPath`. Assim, `Start-TestRunner`,
`Invoke-InnerRunner`, `Debug-TestSequence` e `Invoke-ProjectCycle` usam os mesmos
caminhos. Novos pontos de entrada não precisam calcular os caminhos separadamente com
`$PSScriptRoot`, `Split-Path` e `Join-Path`.

Sem `-ConfigPath`, o ponto de entrada usa o caminho definido pelo processo pai em
`YURUNA_CONFIG_PATH`. Se a variável estiver vazia, usa
`<RepoRoot>/config/current/test.config.yml`. Assim, o serviço do hospedeiro, a
inicialização de VMs de serviço e a verificação de configuração antes de cada ciclo usam o
mesmo arquivo do processo pai. Se faltar algum módulo,
`Initialize-YurunaEntryPointModuleSet` impede a inicialização, informa
`runner.entry_point_module_missing` e não importa nada.

**Códigos de saída.** O código `0` indica sucesso e `1` indica falha na verificação
prévia. O código `2` indica uma verificação inconclusiva. Por exemplo, a admissão de VMs
não consegue determinar se há outros convidados ativos. O comando `Invoke-ProjectCycle`
retorna o código de saída do ciclo ou `2` se o ciclo não foi executado. A drenagem ou
pausa do grupo, uma operação do hospedeiro ou Ctrl+C podem impedir o ciclo.

Quando a verificação prévia falha, `Stop-WithReason` mostra "STOP (exit 1) at
&lt;Step&gt;" e o motivo. Operadores e analisadores de CI podem usar essas informações
para identificar a falha.

<a id="42d38664-0003"></a>

<a id="cycle"></a>

## Ciclo

Cada iteração de `Start-TestRunner.ps1`:

1. Atualiza o framework para a revisão do upstream configurado e relê o
   `test.config.yml` preservado. O atualizador aceita históricos do Git
   reescritos e mantém uma revisão anterior recuperável; conflitos com
   arquivos locais interrompem a tentativa antes de iniciar um ciclo de
   convidado. O projeto usa um novo clone validado separadamente, portanto
   suas atualizações também não dependem da ancestralidade do Git.
2. A cada 7 dias na configuração fornecida (configurável): atualiza as imagens
   base com `Initialize-GuestImage.ps1`. Quando a configuração está ausente, o valor de fallback é 24h.
3. Para cada convidado do plano de ciclo resolvido a partir de `test/test.runner.yml` no
   repositório do projeto (`guestSequence` é o fallback, lido apenas quando esse
   arquivo não fornece um plano):
   - Verifica se `framework/host/<short-host>/<guestKey>/` existe. Se faltar a pasta, o
     teste falha para esse convidado. Os demais ainda são executados, exceto quando
     `cycle.stopOnFailure` está ativo.
   - Limpa a VM de teste anterior.
   - `New-GuestVM.ps1` -> `Start-YurunaVM` -> consulta até estar em execução -> pontos de
     captura de tela -> sequências YAML despachadas pelo planejador de ciclos.
4. Em caso de falha: limpa a VM de teste, exceto quando `cycle.stopOnFailure` está ativo,
   continua com os demais convidados quando permitido e informa a falha do ciclo.
   Um convidado cuja etapa de início ou de carga de trabalho terminou com o kernel
   travado (`guest_kernel_stalled`) é primeiro removido e construído de novo uma vez no
   mesmo ciclo, exceto quando `cycle.stopOnFailure` está ativo ou o ciclo já falhou;
   só uma segunda falha é informada.
   O executor externo residente envia uma notificação após a sequência configurada
   de falhas em `failuresBeforeAlert` e entra na pausa por falha.

Antes de cada entrada de uma cadeia e de cada etapa de uma sequência, a
[verificação da saúde do laboratório](../failure-schema.md#the-lab-health-gate-lab_health_-events) verifica
os serviços declarados pelo laboratório e **retém** o ciclo -- o mesmo estado estacionado
produzido pelo botão *Pause* -- enquanto um serviço que antes respondia está ausente, retomando
quando ele retorna. Um serviço que este hospedeiro nunca alcançou nunca retém o ciclo; assim,
um hospedeiro sem stash ainda falha imediatamente, em vez de ficar estacionado.

O executor remove arquivos temporários obsoletos no início de cada ciclo. Um erro na
limpeza não causa falha do ciclo. Quando um processo .NET termina, o executor pode remover
suas entradas restantes de `clr-debug-pipe-*`, `dotnet-diagnostic-*` e
`CoreFxPipe_PSHost.*`. Remove as entradas temporárias do ambiente de testes após 12 horas.

A função `Get-YurunaStaleTempPattern`, em `framework/automation/Yuruna.Common.psm1`, lista
os nomes permitidos. Entre eles estão `yuruna-browser-profile-*`, as pastas de seed e
arquivos `tmp*.tmp` obsoletos com cabeçalho de transcrição do PowerShell. O executor
mantém todas as outras entradas. No Linux e no macOS, ambas as operações de limpeza
removem apenas entradas da conta que executa os testes. O executor registra quantas
entradas cada operação removeu.

<a id="42d38664-0004"></a>

<a id="modes"></a>

## Modos

Cada sequência declara seu próprio `keystrokeMechanism` (gui|ssh, padrão
gui), selecionando como a infraestrutura de testes controla o convidado:

- `gui` -- injeção de teclas (scancodes do Hyper-V, VNC/CGEvent do UTM).
- `ssh` -- encaminha cargas de trabalho por SSH usando uma chave por hospedeiro em
  `data/ssh/`, que o cloud-init injeta em cada convidado.

As sequências ficam diretamente em `sequences/<name>.yml`; uma variante SSH é um
`<name>.ssh.yml` distinto, selecionado por seu próprio nome.

<a id="42d38664-0005"></a>

<a id="module-responsibilities"></a>

## Responsabilidades dos módulos

Os módulos da infraestrutura de testes compartilhados entre hospedeiros ficam em `framework/runner/modules/`. Todo código específico
do hospedeiro (ciclo de vida de VM, busca de imagens, capturas de tela, mapas de portas, proxy do hospedeiro)
é delegado a um módulo de driver por hospedeiro -- consulte o [contrato
Yuruna.Host](#yurunahost-contract).

Todos os módulos de `framework/runner/modules/` aparecem abaixo, agrupados pela pergunta que
respondem, para que uma nova função possa ser colocada sem procurar na árvore. Quando uma
família tem um módulo irmão por hospedeiro ou plataforma, os irmãos compartilham uma linha: eles
não contêm lógica além de conectar sua plataforma ao registro da família, portanto
nunca são o local adequado para algo novo.

**Mecanismo de sequências e planejamento de ciclos** -- o que é uma etapa e quais etapas um
ciclo executa:

| Módulo | Finalidade |
|--------|---------|
| `Test.SequenceEngine`  | Controlador do mecanismo: o laço de etapas, `Wait-ForText` e callbacks de contexto para os manipuladores registrados -- consulte [Camadas do mecanismo de sequências](#sequence-engine-layering) |
| `Test.SequenceHandler` | Catálogo de scriptblocks Handler dos verbos integrados |
| `Test.WebHandler`      | Scriptblocks Handler dos sete verbos de página (webOpen a webClose), importado por último por Test.SequenceHandler |
| `Test.Action`  | Registro de metadados por verbo (FailureLabel, requisitos de capacidade, sinalizadores de comportamento do mecanismo), consumido pelo mecanismo e pela barreira de capacidades |
| `Test.SequenceVariable`| Substituição de `${var}` e `${ext:area.Method(...)}` no texto das etapas |
| `Test.SequenceResolve` | Analisa o YAML de uma sequência e resolve um nome de sequência para um arquivo no caminho plano de busca |
| `Test.StepPhrase`     | Lê as bibliotecas `_phrases.yml` e transforma uma sentença de etapa em etapas de ação |
| `Test.SequencePlanner` | Constrói o plano por ciclo a partir de `test.runner.yml` e da cadeia de `guestPrerequisites` de cada sequência |
| `Test.SequenceRunner`  | Auxiliares de planejamento + execução de cadeias para `Debug-TestSequence.ps1` |
| `Test.SequenceFailureState` | O armazenamento único de slots de falha ancorado em `$global:`, lido e gravado tanto pelo mecanismo quanto pelo catálogo de manipuladores |
| `Test.SequenceSecret`  | Os valores que uma execução resolveu como segredos e o filtro de texto sobre eles, ativo somente quando `YURUNA_SECRET_FILTER` é `1` |
| `Test.WorkloadProtocol` | Os quadros, limites, ids de operação e o texto de instantâneo compartilhados pelo servidor MCP de cargas de trabalho e seu worker |
| `Test.WorkloadSession` | O executor, as variáveis, o diário e a validação do worker de uma sessão de carga de trabalho |
| `Test.WorkloadRuntime` | A posse do runtime por uma sessão de carga de trabalho: a concessão, o ciclo proprietário e o processo filho de reexecução |
| `Test.WorkloadSequenceFile` | O texto de uma sequência salva e sua publicação sem sobrescrita |
| `Test.Orchestrator`    | Executa as sequências internas de uma sequência de orquestração no mesmo processo, sob um único ciclo de `status.json` |
| `Test.GuestStartup` / `Test.GuestWorkload` | Os dois blocos do executor: o planejador percorre cada cadeia de dependências de nível superior, envia as sequências `start.*` para o primeiro e todas as demais para o segundo |
| `Test.Capability`      | [Matriz de capacidades](#42d38664-000f) e barreira do plano de ciclo (recusa ciclos cujas sequências precisam de um backend de E/S do hospedeiro não conectado) |
| `Test.WarmResume`      | Para quais classes de falha uma retomada no mesmo local é correta, além do checkpoint que indica em qual etapa retomar |
| `Test.Backoff`         | Cálculo compartilhado de atraso entre consultas (exponencial, com variação aleatória) para todos os laços que esperam por estado no sistema de arquivos |

Os módulos despachantes usam a convenção de nome de arquivo `Test.<exported-cmdlet>.psm1`, para que
buscas no código e links da interface de status cheguem ao ponto de entrada exportado.

**Controlar e observar o convidado** -- teclado, mouse, tela, OCR, SSH:

| Módulo | Finalidade |
|--------|---------|
| `Test.HostIO`          | Registro de provedores de E/S por hospedeiro para `Send-VMKey` / `Send-VMText` / `Send-VMClick` -- consulte [Registro de E/S do hospedeiro](../host-io.md) |
| `Test.HostIO.{HyperV,Kvm,Utm}` | Conexão apenas por registro: associa cada plataforma de hospedeiro a seus backends. Sem lógica |
| `Test.Transport`       | As implementações dos backends -- scancodes PS/2, VNC/RFB, AppleScript/CGEvent -- e as janelas de estabilização de que precisam |
| `Test.KeyCodeRegistry` | Tabelas de códigos de tecla e caracteres por transporte, consultadas pelos transportes |
| `Test.VncProvider`     | Registro de conexões VNC + `Repair-VncConnection`, que obriga o próximo envio de teclas a refazer o handshake depois que um identificador em cache fica obsoleto e informa `{ Attempted, Effective, Mechanism }` |
| `Test.ScreenshotProvider` | Registro de provedores de captura de tela + `Repair-ScreenshotRing`, que limpa o anel de quadros de uma VM depois de uma recuperação a frio |
| `Test.OcrEngine` / `Test.Tesseract` | [Provedores OCR](../ocr.md) intercambiáveis e os auxiliares para localizar / instalar / chamar o Tesseract |
| `Test.OcrMatch`        | Normalização e correspondência tolerantes ao OCR (grupos de confusão) + o combinador de múltiplos mecanismos |
| `Test.OcrPath`         | `Resolve-OcrImagePath` -- copia uma captura para um caminho temporário curto quando o caminho real ultrapassa o limite de caminho de um mecanismo de OCR nativo; compartilhado pelos provedores Tesseract e WinRT |
| `Test.Ssh`             | Chaves SSH por convidado, as opções obrigatórias de chave do hospedeiro e os auxiliares `ssh` / `scp`, e o túnel que uma sessão web mantém aberto (`Start-GuestSshTunnel`, `Stop-GuestSshTunnel`) |
| `Test.WebSession`      | Sessões web: o comando de lançamento do navegador no convidado, a tabela de sessões (`Open-GuestWebSession`, `Close-GuestWebSession`) e onde uma sessão termina; o cliente do protocolo DevTools, o leitor e o localizador de página, e as operações de página que os verbos de página chamam (Connect-WebCdp, Read-WebPageForest, Invoke-WebPageClick) |

**Plataforma do hospedeiro** -- o que esta máquina é e quais condições precisa atender para um ciclo executar:

| Módulo | Finalidade |
|--------|---------|
| `Test.HostContract`    | Fachada fina que reexporta os quatro módulos irmãos `Test.Host*`; código novo importa o módulo irmão diretamente |
| `Test.HostDetection`   | Descoberta da plataforma de hospedeiro, mapeamento de pastas de hospedeiro, derivação de nomes de VM de teste, verificações de requisitos mínimos |
| `Test.HostBootstrap`   | `Initialize-YurunaHost` -- importa o driver `Yuruna.Host` correspondente para a sessão do executor |
| `Test.HostCondition` (+ `.Mac`, `.Windows`, `.Linux`) | Fachada + trios Set/Assert/AssertMinimum por plataforma -- consulte [Registro de condições do hospedeiro](#host-condition-registry) |
| `Test.SourceSelection` | Configurações de origem do hospedeiro lidas antes da primeira atualização, URLs de origem sem credenciais, a seleção de origem instalada e o portão de origem do git |
| `Test.GitOutageFixture` | Fixture de teste: redireciona o tráfego Git do GitHub e as sondagens diretas para substitutos em loopback, restaurados ao descartar |
| `Test.HostGit`         | Atualização do framework no início do ciclo (`Invoke-GitPull`), hashes curtos de HEAD, substituição verificada do clone do projeto, diagnóstico de PIDs que bloqueiam arquivos no Windows após falhas de `Remove-Item` (Restart Manager / scanner de diretório atual da PEB), respostas de acesso ao repositório para interfaces do grupo (`Get-HostRepositoryAccess`) e instalações sob demanda da PSGallery (`powershell-yaml`, `PSScriptAnalyzer`), que o PowerShell 7 não inclui |
| `Test.HostAutomationState` | Registra o valor anterior de cada ajuste do hospedeiro antes de `Enable-TestAutomation` gravá-lo, para que `Disable` possa restaurar, em vez de adivinhar |
| `Test.HostFacts`       | Os dados de hardware da própria máquina no formato servido por `/control/host-facts`, incluindo as regras de contagem de armazenamento |
| `Test.HostSampling`    | Evidências limitadas de desempenho do hospedeiro, retidas independentemente do executor interno: inventário de contadores, estado de energia, snapshots das VMs e o veredito de livelock de VM (`Start-YurunaHostSampling`, `Get-YurunaVMLivelockVerdict`) |
| `Test.HostMemoryMetrics` | Medidores nativos de memória do Linux e do macOS que o serviço do hospedeiro exporta; uma amostra ilegível ou incompleta nunca é informada como zero |
| `Test.HostMetricsExporter` | Converge o exportador de métricas do hospedeiro Windows, o endpoint Prometheus por hospedeiro para memória comprometida, CPU, disco e estado das VMs Hyper-V: aquisição do pacote, serviço, regra de firewall e sondagem (`Set-YurunaHostMetricsExporter`). Melhor esforço; nunca lança exceção |
| `Test.HostIdentity`    | Impressão digital do hardware + recuperação de uuid confirmada pelo operador, que impede que o histórico no grupo de um hospedeiro reinstalado se bifurque |
| `Test.HostIdentitySeed` | `Resolve-SeededHostID` -- a semente derivada do hardware para um novo `host.uuid`, derivada apenas quando necessária, com alternativa aleatória quando o hardware não está disponível ou `YURUNA_HOST_ID_SEED` é `random` |
| `Test.HostAddressBeacon` | Parte de envio da descoberta de endereços: anuncia novamente este hospedeiro quando seu endereço muda, em vez de esperar pela consulta do agregador |
| `Test.VMUtility`       | Auxiliares de VM entre hospedeiros, compartilhados por todos os drivers Yuruna.Host |
| `Test.ServiceGuest`       | Relação de VMs de serviço e a sondagem de acessibilidade que as traz de volta após uma reinicialização do hospedeiro; a política Preserve/Repair que decide o significado de um estado desconhecido (`Get-ServiceGuestRuntimeState`), e a restauração que contém o motivo de cada sondagem, ignora um serviço parado pelo operador e verifica o endpoint do consumidor dentro de um prazo compartilhado |
| `Test.ServiceCensus`   | Inventário passivo de VMs de serviço gravado pelo sinalizador de endereço sem nenhuma chamada a Apple Events, as intenções de parada/início publicadas pelos scripts de serviço, bloqueios de operação por chave de serviço e as linhas de identidade capturadas pelo reparo do hospedeiro antes de interromper qualquer coisa |
| `Test.SingleFlightLock` | Bloqueio exclusivo entre processos baseado em um bloqueio de arquivo do sistema operacional mantido aberto durante toda a operação, não apenas na gravação de seus metadados: esperas limitadas, ordem de bloqueios (HostOperation, depois ServiceKey e depois um de Admission, CensusMerge ou Gate), exclusão verificada pelo próprio mecanismo e verificações de qualificação do estado, propriedade e sistema de arquivos |
| `Test.HostRepair`     | Worker de reparo do hospedeiro e suas partes independentes de hospedeiro: a declaração de nível de reparo (`Get-VirtualizationRepairRung`, disponível apenas onde existe executor e a plataforma é qualificada), o orçamento de 915 segundos e suas fases, a tabela de vereditos e códigos de saída, a projeção pública `host-repair.state.json` e seu publicador de heartbeat, o resumo de capacidades e o vetor de argumentos do worker. Não importa drivers, para que o serviço do hospedeiro possa carregá-lo |
| `Test.HostOperationJournal` | O diário de solicitações de operações do hospedeiro (um registro crítico na raiz privada): admissão sob seu próprio bloqueio, reivindicação, nova tentativa e abandono, registros de recuperação e as obrigações que um reparo precisa cumprir, a reserva para início de ciclo e os sujeitos registrados da concessão de automação |
| `Test.HostOperationAuthorization` | Autoriza o reparo remoto do hospedeiro via `Test-YurunaHostRepairAuthorization` no listener e fornece o resumo do estado remoto. Gera e verifica provas versionadas com relógio e tolerância de desvio explícitos. O módulo armazena uma chave de verificação por hospedeiro e exige acesso exclusivo do proprietário, ausência de links e correspondência do hospedeiro. Fornece funções para `operate/lab/Set-HostRepairCredential.ps1`, entre elas `ConvertTo-YurunaHostRepairHostKeyLine`, que formata a chave como um segredo de uma linha. Importa apenas `Yuruna.Globalization`. A suíte verifica os vetores de teste que compartilha com o verificador Go. |
| `Test.HostServiceFirewall`  | Regra de permissão por sistema operacional que torna a porta do host-service acessível pela LAN |
| `Test.RootArtifact`    | Encontra e limpa o estado pertencente ao root deixado por uma execução de um ponto de entrada com `sudo` (apenas Unix) |

**Ciclo de vida do executor** -- iniciar, supervisionar e recuperar o laço:

| Módulo | Finalidade |
|--------|---------|
| `Test.Prelude`         | O conjunto canônico de caminhos, inicialização do conjunto de módulos e contrato dos códigos de saída usados por todo ponto de entrada |
| `Test.OuterRunner` | O laço permanente -- consulte [Executor externo](../runner-outer-loop.md) |
| `Test.InnerRunner` | Auxiliares por ciclo conduzidos ao longo de um ciclo pelo executor interno |
| `Test.RunnerWatchdog`  | Watchdog de heartbeat de etapas em processo separado; encerra um processo interno travado |
| `Test.RunnerHeartbeat` | Um temporizador no pool de threads mantém o heartbeat do processo atualizado enquanto o runspace está bloqueado |
| `Test.FaultInjection` | Pontos de falha nomeados que os testes de caos disparam dentro do laço composto, armados apenas por `YURUNA_FAULT_POINTS` mais um marcador na pasta de runtime |
| `Test.RunnerState`     | Máquina de estados explícita do executor externo, com estado persistido + eventos de transição NDJSON |
| `Test.RunnerAttemptHistory` | Diretórios de evidências por tentativa em `runner-attempts/`, artefatos de falha do executor externo e o índice limitado do histórico, reconstruído a partir das evidências retidas (`Update-RunnerAttemptHistory`) |
| `Test.RunnerElevation` | Contrato de elevação no lançamento: resolvê-la uma vez enquanto um operador está presente, ou recusar o início |
| `Test.PrivateStateRepair` | `Repair-YurunaStartupPrivateState` -- recupera as permissões do estado privado na inicialização do executor ou do host-service; eleva privilégios apenas sob solicitação interativa explícita e nunca solicita nada a um chamador não assistido |
| `Test.SingleInstance`  | Proteção por pidfile compartilhada pelo trio de executores (`Get-RunnerInstanceState`, `Stop-StaleRunner`); o construtor da tabela de processos e o classificador de identidades que decidem quais processos executores um reparo pode parar, a barreira do executor que suspende novas criações durante um reparo, o token de transferência e a confirmação de prontidão que trazem o executor de volta, e o registro persistido de lançamento do qual parte um executor retomado |
| `Test.InnerSpawn`      | `New-InnerRunnerArgumentList` -- construtor de argv para `pwsh -Command` que preserva tipos na criação do processo externo->interno; `Start-YurunaDetachedProcess`, que inicia um worker que sobrevive ao processo que o lançou e o confirma com um handshake |
| `Test.Recovery`        | Varredura na inicialização que detecta e arquiva cada classe de estado obsoleto deixada por um ciclo que travou; seu modo de preservação durante a transferência mantém os controles do operador e os registros do executor recuperado quando um reparo reinicia o executor |
| `Test.HostRepairTrigger` | Política de reparo automático do hospedeiro: evidências de tempo limite do hipervisor por ciclo, a contagem persistida, o orçamento de tentativas por dia UTC e a decisão de reparo pós-ciclo do executor residente -- consulte [cycle.automaticHostRepairStallThreshold](../test-config.md) |
| `Test.OuterLog`        | Gravador de `outer.log` com carimbo de data/hora, compartilhado pelo executor externo e pelo worker de reparo do hospedeiro; nunca lança exceção quando o diretório de execução não está definido |

**Configuração**:

| Módulo | Finalidade |
|--------|---------|
| `Test.Config`          | Leitor YAML com cache (`Read-TestConfig`, `Get-TestConfigValue`), usado por todos os executores / pontos de entrada |
| `Test.ConfigValidator` | `Test-AgainstSchema`, `Test-NonBlankValue`, `Test-RepoFreshness` -- a camada de regras, reutilizável por qualquer script de verificação |
| `Test.ConfigPreflight` | `Invoke-PreCycleConfigCheck` -- barreira de `Test-RunnerConfig.ps1` antes do ciclo, compartilhada por todos os pontos de entrada |
| `Test.TemplateReconciliation`      | Reconciliação de `test.config.yml` ativo <-> modelo fornecido no início do ciclo |
| `Test.ConfigNaming`    | A tabela de chaves aposentadas: caminho pontuado antigo -> novo caminho + fator de unidade, compartilhada pelo validador e pelo regravador |
| `Test.HostConfigSync` | Copia a configuração de um hospedeiro de referência do grupo para este hospedeiro, convertendo os valores específicos da plataforma de hospedeiro |
| `Test.ConfigurationServiceCA` | CA de configuração por hospedeiro (mTLS) que sustenta o serviço de configuração: um certificado de servidor, um certificado de cliente por VM |
| `Test.LogLevel`        | Cascata canônica de níveis de log (`Resolve-LogLevel`, `Use-LogLevelFromEnv`) -- consulte [Cascata de níveis de log](../loglevels.md) |

**Logs, status e telemetria**:

| Módulo | Finalidade |
|--------|---------|
| `Test.Log`             | Responsável pelo sistema de arquivos do ciclo: pasta do ciclo, subpastas por convidado, `cycle.events.ndjson`, `manifest.json` |
| `Test.Output`          | Contagem PASS/FAIL/WARN por script + faixa `Write-Summary`, reutilizada em `Test-RunnerConfig` e nos scripts de verificação |
| `Test.LogRotation`     | Rotação de N arquivos limitada por bytes para arquivos que só recebem acréscimos e não dependem do ciclo |
| `Test.YurunaDirectory`       | Resolve e cria `$env:YURUNA_LOG_DIR` / `$env:YURUNA_RUNTIME_DIR` |
| `Test.Status`          | Ciclo de vida de `status.json`, incluindo o bloqueio de ciclos aninhados |
| `Test.EventSchema`     | Valida cada registro NDJSON no ponto de emissão, para que um erro de digitação de campo seja detectado antes de chegar ao disco |
| `Test.Message`         | O envelope de mensagem versionado que atravessa um limite de processo, persistência ou rede: um código com namespace, argumentos tipados seguros para JSON e um detalhe limitado e com dados sensíveis ocultados (`New-MessageEnvelope`, `Test-MessageEnvelope`), mais o único conversor para campos legados |
| `Test.Locale`          | Decisões de localidade: o manifesto de localidades suportadas, tags canônicas, seleção por `Accept-Language` e o contexto imutável de um ciclo, comando ou solicitação (`New-LocaleContext`) |
| `Test.Catalog`         | Renderiza uma chave de mensagem a partir dos catálogos compilados em uma localidade resolvida, com categorias de plural e formatação numérica da localidade (`Format-CatalogMessage`) |
| `Test.Performance`            | Uma linha JSONL de desempenho por execução de etapa, um arquivo por ciclo; linhas de fase (fases do preâmbulo, encerramento, atrasos, pausa após falha, ciclos inteiros) por dia UTC, e o orçamento de tempo de ciclo aprendido |
| `Test.PerformanceAggregate`   | Agrupa linhas de desempenho por invocação de sequência, contando uma única vez o trabalho envolvente, e associa um checkpoint à sua execução (`ConvertTo-PerfSequenceAggregate`, `Find-PerfCheckpoint`) |
| `Test.Provenance`      | Lê o arquivo auxiliar de proveniência da imagem base gravado por `Initialize-GuestImage.ps1` |
| `Test.FrameworkSource` | De qual snapshot do framework uma VM de serviço foi construída e se o convidado recorreu ao espelho público |
| `Test.PortOwner`       | `Get-PortListenerPid` (HTTP.sys do Windows + lsof do Unix) + `Resolve-PortOrphan` para a porta do host-service |
| `Test.Notify`          | Despachante fino para as extensões de notificação ativas (`Send-Notification -EventCode -EventMessage -EventNote`); a extensão padrão entrega e-mails pelo Resend |
| `Test.HostControlRoute` | Auxiliares sem driver por trás das rotas de reparo do hospedeiro, início de ciclo e diagnóstico do hospedeiro do serviço do hospedeiro: leitor limitado do corpo da solicitação, validação da solicitação, respostas de admissão e o resumo `repair` em `/control/control-status` |
| `Invoke-CycleRequestWorker.ps1` / `Invoke-HostDiagnosticWorker.ps1` | Workers independentes que o serviço do hospedeiro lança para *Save and start cycle* e para o diagnóstico do hospedeiro, para que uma limpeza lenta ou uma sondagem travada nunca bloqueie o listener |

**Classificação de falhas e recuperação**:

| Módulo | Finalidade |
|--------|---------|
| `Test.FailureTaxonomy` | Arrays canônicos `FailureClass` / `Severity`; um módulo folha lido por todos os outros consumidores |
| `Test.Remediation`     | Despachante de classe de falha -> recuperação (`Register-RecoveryHandler`) -- consulte [Esquema de falha](../failure-schema.md) |
| `Test.GuestQuarantine` | Quarentena do convidado após N falhas da mesma classe, excluindo falhas do hospedeiro |
| `Test.Diagnostic`      | Captura do convidado após falha e sua cadeia de estratégias -- consulte [Captura de diagnóstico por ciclo](#per-cycle-diagnostic-capture) |
| `Test.DiagnosticPreservation` | A retenção durável da VM com falha (`diagnostic-preserve.json`): registrada antes que a captura possa lançar exceção ou travar, ela suspende o executor antes da recuperação ou da limpeza da VM até que o operador libere as evidências |
| `Test.GuestNetworkCrossCheck` | Sondagem, a partir do hospedeiro, do proxy de cache e do convidado após uma falha, que distingue um convidado que perdeu seu endereço de um proxy que parou de responder (`network-cross-check.json`); nunca lança exceção |
| `Test.SnapshotManifest`| Arquivos auxiliares de snapshots, para que uma restauração possa recusar um snapshot que não reconhece |
| `Test.RecoveryContract` | O formato único de resultado que todo ponto de entrada retorna -- resultados, classes de falha do executor, estados de recuperação, impressão digital da falha, ocultação de dados sensíveis, evidências e resultados das etapas -- e sua persistência de melhor esforço |
| `Test.RecoveryLedger`  | O `recovery.ledger.ndjson` somente de acréscimo que limita o que o executor repara por conta própria, o registro de reparos e o protocolo que executa um deles: grava antes de agir, e um ledger ilegível conta como orçamento esgotado |
| `Test.RecoveryProbe`   | As sondas que a pausa após falha executa, em um processo de curta duração (`Invoke-RecoveryProbe.ps1`), para saber que uma condição do hospedeiro (`hypervisor_unresponsive`, `host_network_degraded`, `pool_storage_full`) foi resolvida |
| `Test.RecoveryActions` | Os quatro reparos registrados no ledger (`Register-BuiltinRecoveryAction`): mover para o lado um bloqueio obsoleto do git, repetir o clone do projeto, encerrar antecipadamente a pausa após falha e encerrá-la quando uma sonda de recuperação informa que a condição foi resolvida |
| `Test.CredentialProvider` | Auxiliares de inspeção / reparo apenas para testes sobre o [registro de login de componentes](../authentication.md#component-registry-login) |

**Grupo e laboratório** -- tudo o que só faz sentido com mais de uma máquina:

| Módulo | Finalidade |
|--------|---------|
| `Test.PoolSync`        | Obtém a configuração do grupo (associação + configuredState) e a reconcilia no executor externo |
| `Test.PoolPlanner`     | Lê o manifesto do grupo -- os repositórios de framework e projeto do grupo -- para o executor |
| `Test.PoolAdmin`       | Auxiliares por trás da CLI pool-admin; cada alteração é validada por esquema antes de ser confirmada |
| `Test.PoolStorage`     | Compartilhamento SMB3 opcional como camada durável para a saída dos ciclos, com replicação para o armazenamento do grupo para confirmar ciclos e recuperar espaço |
| `Test.PoolPush`        | Envia o NDJSON de um ciclo para o agregador por HTTPS com CA fixada, fechando a lacuna entre consultas |
| `Test.PoolNotifier`    | Entrega os alertas de degradação do grupo do agregador pela extensão de notificação, com fila no compartilhamento |
| `Test.PoolWorker`      | Conversão de um hospedeiro independente em worker do grupo e desativação dos serviços locais que, caso contrário, ganhariam a consulta |
| `Test.Lab`             | Formato do cofre do laboratório e consulta de credenciais da máquina; somente leitura, nunca cria uma credencial |
| `Test.LocalLabStorage` | Transforma uma máquina em seu próprio servidor SMB de grupo/stash, para que um laboratório com um único hospedeiro exercite o caminho de rede |

**Extensões e VMs de serviço**:

| Módulo | Finalidade |
|--------|---------|
| `Test.Extension`       | Carregador das áreas de extensão intercambiáveis em `framework/runner/extension/<area>/`, além de `Get-ExtensionHostAddress` -- onde uma área de serviço é acessível para este hospedeiro -- consulte [API de extensões](../extensions-api.md) |
| `Test.ExtensionService`| O manifesto `service:` declarado por uma área sobre si mesma e o marcador em tempo de execução que indica que este hospedeiro a executa |
| `Test.DownloadAgent` | Ciclo de vida do agente de download no hospedeiro: o marcador, a sondagem de prontidão, o endereço publicado |
| `Test.CachingProxy` | Estado da VM de cache entre ciclos (senha de administrador + IP) -- consulte [Cache](../caching.md) |
| `Test.CachingProxyLock` | Bloqueio de serialização ao redor de reconstrução do proxy de cache / gravações de mapas de portas e a decisão de adotar se saudável |

**Primitivas compartilhadas** -- módulos folha sem dependências da infraestrutura de testes:

| Módulo | Finalidade |
|--------|---------|
| `Test.Registry`        | `New-YurunaRegistry` -- a primitiva de conjunto de closures + âncora global sobre a qual todos os registros acima são construídos |
| `Test.StateFile`       | Gravador atômico de arquivos auxiliares -- consulte [Arquivos auxiliares de estado](#state-sidecars) |
| `Test.CriticalRecord`  | Registros privados com checksum e número de geração, uma geração anterior mantida e gravações limitadas e descarregadas (durabilidade diante de falha do processo), para estado que autoriza uma alteração |
| `Test.Hash`            | Array de bytes -> hexadecimal em minúsculas, para que todos os chamadores de hash compartilhem uma codificação |
| `Test.CanonicalJson`   | `ConvertTo-CanonicalApprovalJson` -- um texto JSON determinístico (chaves em ordem ordinal, números na cultura invariável, sem espaços em branco insignificantes) para digests comparados byte a byte |
| `Test.LocalizationExchange` | O modelo de linhas da troca de localização -- termos, mensagens, documentos e escalares do projeto como linhas com uma identidade e um digest de origem -- e o digest da solicitação que vincula uma resposta à sua solicitação |
| `Test.Assert`          | O vocabulário de asserções das suítes e as estruturas de apoio dos testes -- consulte [Um único vocabulário de asserções](#one-assertion-vocabulary). Importado apenas por suítes, nunca pelo código da infraestrutura de testes |
| `Test.MacUtmFakeHost`  | Suporte a testes: um hospedeiro macOS/UTM substituto (`utmctl`, `osascript`, `pgrep` e outros simulados) para as suítes do driver macOS `Test.MacVirtualizationResponsive`, `Test.MacUtmLifecycle` e `Test.MacUtmBoundedNative`. Importado apenas por suítes |
| `Test.CatalogSource`   | Suporte a testes: `Get-CatalogSourceMessage` resolve as chaves literais de catálogo em um corpo de código-fonte inspecionado para seu texto compilado em inglês. Importado apenas por suítes |
| `Test.ProductGlobalization` | Suporte a testes: `Invoke-ProductGlobalizationCheck` executa as verificações Node, Go ou Pester do próprio produto e falha quando um processo de teste ou uma linha obrigatória falha. Importado apenas por suítes |

<a id="42d38664-0006"></a>

<a id="testconfig-role-pyramid"></a>

### Pirâmide de funções de Test.Config*

Três dos módulos `Test.Config*` da tabela se dividem por função:
`Test.Config` é o leitor YAML com cache baseado em mtime (a camada de dados);
`Test.ConfigValidator` contém as primitivas de esquema + atualidade (a
camada de regras), reutilizáveis entre chamadores; `Test.ConfigPreflight` é a
barreira antes do ciclo que inicia `Test-RunnerConfig.ps1` e recusa o ciclo diante de
itens FAIL (a camada de política).

<a id="42d38664-0007"></a>

<a id="yurunahost-contract"></a>

### Contrato Yuruna.Host

`Initialize-YurunaHost` (em `Test.HostContract`) importa o driver correspondente
com base na plataforma de hospedeiro:

| Plataforma de hospedeiro | Driver |
|-----------|--------|
| `host.windows.hyper-v` | [`framework/host/windows.hyper-v/modules/Yuruna.Host.psm1`](../../framework/host/windows.hyper-v/modules/Yuruna.Host.psm1) (real) |
| `host.macos.utm`       | [`framework/host/macos.utm/modules/Yuruna.Host.psm1`](../../framework/host/macos.utm/modules/Yuruna.Host.psm1) (real) |
| `host.ubuntu.kvm`      | [`framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1`](../../framework/host/ubuntu.kvm/modules/Yuruna.Host.psm1) (real) |

O driver exporta um conjunto fixo de funções de contrato que cobre o ciclo de
vida de VMs (`New-YurunaVM`, `Start-YurunaVM`, `Stop-YurunaVM`, `Stop-YurunaVMForce`, `Remove-YurunaVM`,
`Rename-YurunaVM`, `Get-VMState`), inventário de VMs (`Get-VMName`), gerenciamento de
snapshots (`Save-VMDiskSnapshot`, `Restore-VMDiskSnapshot`, `Test-VMDiskSnapshot`, `Get-VMDiskSnapshotState`),
console de VM (`Test-VMConsoleOpen`, `Restart-VMConsole`), busca de imagens
(`Save-YurunaVMImage`, `Get-YurunaVMImagePath`), E/S de VM (`Send-VMText`, `Send-VMKey`, `Send-VMClick`,
`Get-VMScreenshot`, `Get-VMConsoleHandle`), descoberta (`Wait-VMIP`, `Get-VMIP`,
`Get-VMMacAddress`, `Update-GuestNeighborCache`), rede (`Get-ExternalNetwork`,
`New-ExternalNetwork`, `Test-CacheVMOnExternalNetwork`), mapas de portas e
endereços do hospedeiro (`Add-PortForwarding`, `Remove-PortForwarding`, `Get-BestHostIP`,
`Get-GuestReachableHostIP`), proxy de cache (`Resolve-CachingProxyUrl`,
`Get-CacheVMIP`), proxy no hospedeiro (`Set-HostProxy`,
`Clear-HostProxy`, `Remove-HostProxy`, `Get-HostProxyBackupPath`), verificações de virtualização
(`Assert-Virtualization`) e reparo de virtualização
(`Invoke-VirtualizationProbe`, uma sondagem limitada e somente de leitura do
canal de controle do hipervisor, e `Start-VirtualizationServiceIfStopped`, que
inicia um serviço de hipervisor apenas diante de evidência positiva de que está parado).
`Test.HostDriverContractParity` verifica se os três drivers definem, exportam e
declaram todos os verbos do contrato, e `Test.KvmStartIfStopped` e
`Test.HyperVVirtualizationResponsive` cobrem os dois verbos em KVM e Hyper-V.
Ao ser carregado, cada driver entrega suas exportações a
`Assert-YurunaHostContractCoverage`, que recusa a importação com uma única
mensagem que nomeia todos os verbos ausentes, de modo que um driver nunca é
carregado com apenas parte do contrato.
Observações por hospedeiro para os contratos que
divergem de formas operacionalmente significativas (snapshot + renomeação, E/S
de tela):
[Ações de sequência e contratos de hospedeiro](../test-sequences.md#yurunahost-contract).

Em cada ciclo, o planejador lê os nomes das sequências de carga de trabalho
em `data/work/project/test/test.runner.yml` para criar o plano de ciclo.
Para cada sistema operacional convidado, o planejador obtém a cadeia de
dependências de `guestPrerequisites` na sequência. O executor rejeita
o identificador anterior `resource` para essa cadeia.
[`Test.SequenceEngine.psm1`](../../framework/runner/modules/Test.SequenceEngine.psm1)
executa cada entrada da cadeia.

`Invoke-GuestOSSequence` executa as sequências cujos nomes começam com `start.`.
`Invoke-GuestWorkloadSequence` executa as demais sequências.
O planejador lê cada cadeia, de modo que todos os sistemas operacionais
podem usar o mesmo código PowerShell.
Para conhecer a arquitetura, consulte [Módulos de teste](../../framework/runner/modules/README.md).

<a id="42d38664-0008"></a>

<a id="runtime-directories"></a>

## Diretórios de execução

O executor lê os arquivos de `framework/runner/` e grava os dados de execução em `data/`.
O exemplo mostra duas das nove [áreas de extensão](extensions-api.md).

```
framework/runner/
+-- sequences/
|   +-- actions.yml
|   +-- _snippets.yml
|   +-- _phrases.yml
|   +-- <name>[.ssh].yml
+-- schemas/
+-- extension/
|   +-- authentication/
|   |   +-- default.psm1
|   |   +-- authentication.contract.yml
|   +-- notification/
|       +-- default.psm1
|       +-- notification.contract.yml
+-- screenshots/<guestKey>/
|   +-- schedule.json
|   +-- reference/<checkpoint>.png
+-- status/
    +-- index.html
    +-- diagnostics.html
    +-- config.html
    +-- yuruna.common.css
    +-- yuruna.common.js
    +-- status.json.template

data/
+-- runtime/
+-- log/
+-- perf/
+-- extension/authentication/events.log
+-- captures/
|   +-- sequences/
|   +-- training/<guestKey>__<checkpoint>.png
+-- ssh/
    +-- yuruna_ed25519
    +-- yuruna_ed25519.pub
```

O diretório `sequences/` contém o catálogo de ações, os trechos compartilhados, as frases
das etapas e os arquivos de sequência. O sufixo `.ssh.yml` identifica a variante SSH.
O diretório `schemas/` contém esquemas JSON em YAML para as extensões e o cofre.
O diretório `status/` contém as páginas e o modelo do serviço de status.

O diretório `screenshots/` é opcional. Para validar capturas de tela, adicione uma programação
com pontos de verificação e limites para cada convidado. Faça o commit de uma imagem de
referência por ponto de verificação. O executor salva as imagens para comparação em
`data/captures/training/`. A ação `takeScreenshot` salva as imagens de diagnóstico em `data/captures/sequences/`.

O padrão de `$env:YURUNA_RUNTIME_DIR` é `data/runtime/`. Esse diretório contém IDs de processos,
sinalizadores de controle, `status.json`, `ipaddresses.txt`, `host.uuid`, `server.err` e `.host-service.ps1`.
Também contém `caching-proxy-service.txt` e `yuruna-caching-proxy-service.yml`.

O padrão de `$env:YURUNA_LOG_DIR` é `data/log/`. Ele contém transcrições HTML, diagnósticos
de OCR e capturas de tela de falhas. O executor grava registros de desempenho em JSONL e
despejos do hospedeiro e do convidado em `data/perf/`. A extensão de autenticação registra
eventos de credenciais em `events.log`. Cada hospedeiro tem seu próprio par de chaves em `data/ssh/`.

A referência por ação (comportamento de cada verbo e observações dos contratos
por hospedeiro) está em [Sequências de teste](../test-sequences.md).

<a id="42d38664-0009"></a>

<a id="extension-areas"></a>

### Áreas de extensão

Cada área inclui código e um contrato em `framework/runner/extension/<area>/`.
`config/template/<area>.config.yml.template` fornece os campos do framework
e a lista `active:` padrão. Para usar outro provedor neste hospedeiro,
coloque o arquivo `<name>.psm1` ao lado de `default.psm1` e declare apenas
a lista `active:` em `config/current/<area>.config.yml`. A autenticação
carrega exatamente um provedor, e as notificações percorrem a lista.

- **authentication** -- cofre de credenciais que simula um provedor externo
  de autenticação. O `vault/current/vault.yml` da extensão padrão persiste entre ciclos
  (Initialize-VaultConnection não faz nada quando o arquivo já
  existe); o comportamento "simulado" é o ramo de criação sob demanda de
  Get-Password (a primeira referência a um nome de usuário gera+armazena uma
  senha; todas as chamadas posteriores retornam o mesmo valor armazenado). As etapas de
  sequência obtêm valores ativos por substituições
  `${ext:authentication.GetPassword(${username})}` /
  `${ext:authentication.NewRandomPassword()}`; as confirmações passam
  pelo verbo de ação `callExtension` (`authentication.SetPassword`). Um
  mutex de sistema nomeado serializa leitura-modificação-gravação entre convidados em paralelo.
- **notification** -- despacho por código de evento (`cycle.failure`,
  `config.smoke`). Assinantes e credenciais de transporte ficam em
  `config/current/transports.yml`, ignorado pelo Git. O modelo rastreado
  fica em `config/template/transports.yml.template`.

Substitua os diretórios de execução e de logs por `$env:YURUNA_RUNTIME_DIR` e
`$env:YURUNA_LOG_DIR` antes do lançamento; o serviço do hospedeiro remapeia os
prefixos de URL.

<a id="42d38664-000a"></a>

<a id="pester-discovery-and-file-scope-variables"></a>

## Descoberta do Pester e variáveis no escopo do arquivo

Uma suíte que cria um `$env:YURUNA_RUNTIME_DIR` temporário deriva seu nome de
`$PID` e mantém esse nome em uma variável de escopo de arquivo NÃO QUALIFICADA
(sem o qualificador `$script:`). Os dois detalhes são essenciais, e as duas falhas são
silenciosas:

- O corpo do arquivo é executado durante a passagem de DESCOBERTA do Pester -- e, quando o
  arquivo é executado como script de entrada, mais uma vez antes dela.
  `$env:YURUNA_RUNTIME_DIR` é global ao processo, portanto a última execução do corpo prevalece,
  enquanto os blocos `It` leem o nome capturado pela primeira. Um GUID por execução
  apontaria, por isso, o módulo em teste para um diretório e as
  asserções para outro; um nome derivado de `$PID` é idêntico em todas as passagens, portanto
  os dois não podem divergir.
- Um bloco `It` executa em um escopo de script novo. Uma leitura qualificada com `$script:` em um
  teste é resolvida NESSE escopo e retorna `$null`, mesmo que o arquivo
  tenha atribuído o nome. Apenas um nome não qualificado percorre a cadeia de escopos até as
  variáveis do próprio arquivo.

A limpeza pertence a `AfterAll` pelo mesmo motivo, nunca ao final do arquivo:
código no nível do arquivo executa durante a descoberta, ANTES de qualquer `It`, portanto um
`Remove-Item` ao final exclui o diretório no qual os testes vão criar estado, em vez de
limpar depois deles.

Fixtures e funções auxiliares pertencem a um `BeforeAll` -- o escopo que o Pester compartilha
com cada `It`. Uma atribuição no escopo do arquivo é resolvida em `pwsh -File <suite>` e
é vinculada como VAZIA em `Invoke-Pester -Path <suite>`, portanto uma suíte escrita assim
relata aprovação de uma forma e falha da outra. Consulte
[Fixtures do Pester no escopo do arquivo](../memory.md#pester-file-scope-fixtures) para a regra
completa, incluindo os três posicionamentos que parecem a armadilha e estão corretos.
`Test.SuiteHelperAdoption.Tests.ps1` faz falhar qualquer suíte que não declara
`BeforeAll`.

<a id="42d38664-000b"></a>

<a id="running-the-suites"></a>

## Executar as suítes

O executor das suítes e a verificação do pre-commit requerem Pester 6.x.
Os instaladores de hospedeiro instalam a versão mais recente dessa linha. Veja
[Instalação do Pester](../install.md#pester-install).
As suítes usam `BeforeAll`/`AfterAll` para preparar e
limpar o ambiente de execução entre as fases de descoberta e execução. Pester 5 e 4
não são compatíveis com o executor.

As suítes **não** fazem parte de um ciclo. Elas executam ao lado da infraestrutura de testes:

```
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1            # everything
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1 -Filter 'Test.Pool*'
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1 -ListOnly  # discovery only
```

Um processo por suíte, para que as importações, o estado global ou uma falha de uma suíte não possam
influenciar o resultado de outra. Cada processo filho define uma `PesterConfiguration` e depois chama
a suíte pelo operador de chamada, em vez de `Invoke-Pester -Path`, que é o
que mantém as suítes com fixtures no escopo do arquivo funcionando enquanto ainda emitem XML NUnit.

**Cada suíte é executada em uma pasta temporária própria.** O executor cria uma pasta
`yrn-suite-<id>` dentro da pasta principal `yrn-run-<id>` da execução (que fica
em `/tmp` no Linux, em `/private/tmp` no macOS ou na pasta temporária do usuário
no Windows) e aponta `TMPDIR`, `TMP` e `TEMP` para ela, de modo que a suíte, o
`TestDrive` do Pester e todos os processos que a suíte inicia gravam ali. A pasta é mantida até o fim da
execução, inclusive depois de um encerramento por tempo limite ou por cancelamento,
e a pasta principal da execução é removida nesse momento; uma pasta que resiste à
remoção é indicada em um aviso. O executor também define
`DOTNET_EnableDiagnostics=0`, para que um processo de suíte encerrado à força não deixe pipes de
depurador nem soquete de diagnóstico do .NET. `framework/tools/Invoke-SingleTestSuite.ps1` faz o mesmo
por conta própria quando é executado diretamente. Depois da última suíte, o executor aplica a
mesma limpeza de arquivos temporários que um ciclo.

No macOS, os fixtures de convidados e instaladores Linux usam Bash, coreutils e
sed da GNU. Os programas de teste em Python de `framework/tools/tests/` e
`framework/host/vmconfig/tests/` também usam Python 3.11 ou mais recente. Instale `bash`,
`coreutils`, `gnu-sed` e `python` pelo Homebrew. O executor então coloca
`<prefix>/opt/bash/bin`, `<prefix>/opt/coreutils/libexec/gnubin`,
`<prefix>/opt/gnu-sed/libexec/gnubin` e `<prefix>/bin` antes do `PATH` do
operador apenas nos processos das suítes, de modo que os arquivos de
inicialização do shell e o próprio `PATH` dele ficam inalterados. Ele encontra o
prefixo por `HOMEBREW_PREFIX`, pelo comando `brew` ou por `/opt/homebrew` e
`/usr/local`, e emite um aviso com o comando `brew install` quando falta
`bash`, `coreutils` ou `gnu-sed`.

```sh
brew install bash coreutils gnu-sed python
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1
```

**Os perfis de inicialização do PowerShell são desativados nos processos das
suítes paralelas.** Antes de iniciar um processo de suíte, o executor define
`DOTNET_MultiCoreJitProfile=(D)` para ele e seus descendentes. Essa opção do .NET
desativa a leitura e a gravação do perfil JIT de inicialização; ela impede que
shells concorrentes corrompam o cache compartilhado `StartupProfileData-*` e
depois falhem com os códigos de saída 134 ou 139
([problema no runtime](https://github.com/dotnet/runtime/issues/121977)).
O shim de suíte única executado diretamente define a mesma opção para seus
descendentes. Os arquivos de cache do operador e o ambiente do shell que chama
o executor permanecem inalterados.

**No Windows, execute as suítes em um PowerShell elevado que tenha o `usr\bin`
do Git for Windows em `PATH`.** Elevação: algumas suítes criam links simbólicos ou regravam o
proprietário de um arquivo, e um token não elevado não tem os privilégios para as duas ações (o
privilégio de link simbólico e `SeSecurityPrivilege`), portanto esses casos falham nessa condição; um
hospedeiro de ciclos Windows também executa elevado. Ferramentas Git: várias suítes executam
`bash`, `chmod` e `openssl`. Em um PowerShell comum, `bash` é o lançador WSL em
`System32`, que não interpreta um caminho Windows, como `C:\x`, como arquivo, e
`chmod` e `openssl` não são encontrados; o Git for Windows inclui os três em
`usr\bin`. As suítes privadas em `dev-only/test` seguem a mesma regra.

**Planeje o tempo.** Três quartos dos processadores lógicos, no mínimo 8 e no máximo
24, executam processos de suíte ao mesmo tempo por padrão (`-ThrottleLimit`). Acima
de três quartos, as suítes, que iniciam seus próprios processos filhos, apenas
atrasam umas às outras: no hospedeiro Ubuntu KVM de referência, de 32 threads, uma
execução completa leva o mesmo tempo com 28 e com 24, e com 32 limites de tempo
dentro das suítes começam a falhar. Um `-ThrottleLimit` explícito pode exceder 24, e
o executor das suítes privadas herda o mesmo padrão. Execuções completas registradas
das suítes versionadas levaram cerca de 5 minutos nesse hospedeiro de referência,
cerca de 7 minutos no macOS e de 17 a 20 minutos no Windows. Uma suíte executa ao
lado de até vinte e três outras por padrão, portanto um limite de tempo dentro de
uma suíte precisa ser atendido em uma máquina ocupada, e um teste que precisa de uma
porta livre não deve presumir que uma porta que acabou de liberar continuará livre.

**Aprovações registradas.** No Linux com `strace` e `python3`, `-Record` usa
`framework/tools/suite_impact.py` para rastrear cada suíte executada. Para cada suíte
aprovada, salva o resultado NUnit. Também salva uma impressão digital de cada caminho que
a árvore de processos leu, sondou, listou ou alterou. Uma execução posterior sem `-All`
pode usar esse resultado enquanto o registro continuar válido.

- Toda entrada registrada está inalterada. Dentro do espaço de trabalho (este
  checkout e cada checkout Git ao lado dele), um arquivo é comparado pelo conteúdo e
  pelo modo, um diretório listado pelos nomes das entradas, um caminho sondado pelo
  que existe nele agora, inclusive a ausência, e um índice Git pelo que ele prepara
  para o commit. Fora do espaço de trabalho, um arquivo que a suíte leu é comparado
  por tamanho, hora de modificação e modo, um diretório listado pelos nomes das
  entradas, e um caminho sondado pelo que existe nele, a menos que seu diretório
  tenha sido listado.
- O contexto está inalterado: o dia do calendário (UTC e local), a raiz, a
  plataforma, a conta, as versões do PowerShell e do Pester, os próprios arquivos do
  executor e o ambiente. Variáveis que apenas identificam um processo, sessão,
  socket ou token ficam fora do ambiente.

Uma suíte não é registrada quando uma entrada mudou enquanto ela executava,
quando ela alterou um caminho que tinha lido, ou quando o strace mostrou um
caminho relativo cujo diretório não era conhecido. Uma suíte rastreada que não é
aprovada executa de novo sem rastreamento, e essa execução decide: o ptrace muda
a forma como um processo rastreado termina, então um teste que limita quanto
tempo um processo leva para terminar pode falhar só por estar rastreado. Uma
suíte que falha assim duas vezes no mesmo dia executa sem rastreamento pelo
resto dele. Uma suíte reutilizada ainda atende às seis condições abaixo, a
partir do seu arquivo NUnit registrado; o relatório a marca como `reused`, e
`suite-results.json` informa o `impact` de cada suíte: por que ela executou e se
foi registrada. Uma execução assim é completa para um commit. Uma release
executa todas as suítes com `-All`, como `-UpdateBaseline` e
`-RegisterNewSuites` sempre fazem. Uma suíte rastreada executa até três vezes
mais devagar quando sonda muitos caminhos, por isso seu limite é quatro vezes o
da execução sem rastreamento. Os registros ficam no diretório Git do clone
(`.git/yuruna/test-impact`); remover essa pasta só faz a próxima execução não
reutilizar nada.

O script `framework/tools/Start-TestWatcher.ps1` mantém os registros atualizados. Ele
calcula a impressão digital do espaço de trabalho a cada segundo e inicia após dois
segundos sem mudanças. As suítes públicas e privadas executam juntas com `-Background`, em
prioridade ociosa, e compartilham o mesmo limite de concorrência. Enquanto houver uma
execução em primeiro plano no clone, o observador não inicia outra suíte. Ele informa as
falhas ou interrupções e tenta de novo mesmo sem mudanças nos arquivos. Um relatório
antigo não substitui um relatório ausente de um processo filho.

O ambiente faz parte de cada registro. Inicie o observador no mesmo tipo de shell que
executa as verificações. Com `-Once`, ele registra cada suíte sem aprovação válida e
termina com o resultado dessa execução. Inicie o observador ao editar arquivos. Uma
execução imediata em primeiro plano usa apenas registros com entradas correspondentes. Ela
executa as suítes alteradas e aquelas que não podem fornecer um registro.

**O código de saída de uma suíte isolada não indica aprovação/falha.** O caminho
independente do Pester não propaga uma execução com falha pelo operador de chamada: uma
suíte cujos testes falham ainda retorna 0, e uma que não descobre nada retorna 0
com zero testes. Por isso, o executor lê o arquivo de resultados e falha em seis
condições -- nenhum arquivo de resultados (falha de processo, erro de análise, tempo limite), falhas ou erros,
zero testes, uma suíte do baseline ausente da execução, uma contagem de testes de
suíte abaixo do baseline ou uma suíte que omitiu mais testes do que o limite do baseline.
As três últimas detectam a perda SILENCIOSA de testes: uma suíte excluída, um `Describe`
que deixou de descobrir metade de seus casos sem avisar e um hospedeiro sem uma
ferramenta de que a suíte precisa, cujos testes omitidos continuam contando no total.

O executor registra todas as omissões em `skipped`. Só as omissões em um
hospedeiro compatível consomem o limite da suíte. O relatório informa a parcela
excluída em `otherHostSkipped`. A atualização do baseline registra a contagem
aplicável. A falta de ferramentas ou privilégios e a indisponibilidade de
serviços em um hospedeiro compatível continuam contando, assim como uma
omissão sem evidência de restrição de plataforma.

Uma condição direta de plataforma, como `-Skip:$IsWindows` ou
`-Skip:(-not $IsLinux)` em `It`, `Context` ou `Describe`, identifica uma
exclusão para aquele hospedeiro. Para um teste condicional, indique os
hospedeiros compatíveis no bloco mais específico, por exemplo com
`-Tag 'Host:linux,macos'`. A tag descreve a aplicabilidade e não omite o
teste. Use uma lista separada por vírgulas com `windows`, `linux` e `macos`.
O motivo da omissão no NUnit preserva a exclusão para verificações futuras.

Quando o limite é excedido, o executor cita os primeiros casos aplicáveis.
`-AllowSkipGrowth` emite um aviso em um hospedeiro de desenvolvimento onde se
sabe que falta uma ferramenta. A execução registra `skipGrowthAllowed`, e a
evidência de versão recusa essa execução.

O executor só encontra arquivos `*.Tests.ps1`. Uma suíte deve citar cada programa de teste
escrito em outra linguagem. A suíte `Test.ToolPrograms` executa os programas Python, de
contrato PowerShell e Node que acompanham as ferramentas. Ela verifica o número mínimo de
testes para cada programa. A suíte falha se nenhuma suíte citar um programa de teste,
versionado ou não. Os padrões são `test_*.py`, `*.test.js`, `*.test.cjs`, `*.test.mjs`,
`*_contracts.*` e `framework/runner/shell/test-*.sh`.

A suíte privada `Test-Ontology` usa, em ordem de preferência, `YURUNA_ONTOLOGY_PYTHON`,
`dev-only/ontology/.venv` e um `python3` que possa importar os pacotes necessários. Veja
`dev-only/ontology/README.md`. A verificação entre repositórios executa os programas de
teste do yuruna-project (`project-tests`). Se houver um checkout adjacente do amisad.dev,
a verificação também executa sua suíte de regressão (`amisad-tests`).

O tempo é informado, nunca julgado. Uma suíte que executou por mais que o dobro
de seus `seconds` registrados e mais que `-SlowdownAllowanceSeconds` (padrão 60)
além deles é exibida como um aviso, começando pelas cinco maiores, e listada em
`slowdowns` no `suite-results.json`. Uma execução nunca falha por isso: o aviso
existe para que um ciclo de retorno que fica mais lento seja notado antes que
uma suíte atinja seu limite de encerramento.

Uma suíte que falha na execução paralela executa mais uma vez, sozinha, depois
dela (até dez suítes; não com `-FailFast` nem com limite de concorrência 1). Sua
linha registra `alone` como `passed` ou `failed`, sua linha de problema diz qual
dos dois, e uma suíte aprovada sozinha é listada em `loadSensitive`: suas margens
de tempo não se mantêm sob a carga de uma execução paralela. Uma suíte cujo
processo foi encerrado pelo hospedeiro antes de gravar um arquivo de resultados
é executada sozinha da mesma forma: uma morte por sinal no Linux e no macOS
(saídas de 129 a 159, como 134 para SIGABRT e 139 para SIGSEGV) ou um código
de exceção no Windows (`0xC0000005`, `0xC00000FD`), nunca um código atribuído
pelo shim, pelo pwsh ou pelo executor (0 a 2, 124 a 126). Sua linha registra
`alone` como `load-crash` quando ela passa na nova execução, e ela entra em
`loadSensitive` com as demais; uma falha de processo que se repete recebe
`failed`, e um processo que terminou por conta própria sem um arquivo de
resultados (um erro de script) não é executado novamente. O veredito é o da
primeira execução em qualquer caso, e o resultado da execução isolada é
mantido ao lado dele como `nunit-<suite>.alone.xml`.

Se um processo continuar ativo após o término da suíte, o executor o encerra e emite um
aviso. Ele lista o processo em `leftovers` em `suite-results.json` e na linha da suíte. O
resultado da suíte não muda. No Linux e no macOS, o executor identifica esses processos
pela pasta temporária da suíte no ambiente. Se um trabalhador falhar, ele informa que a
suíte está incompleta (rc 126), e o executor termina as outras suítes.

O script `framework/tools/Invoke-SingleTestSuite.ps1` expõe apenas `$PesterPreference` à
suíte. Todas as outras variáveis do script são privadas. Assim, um mock que lê um nome
indefinido não recebe nenhum valor, tanto na execução isolada quanto no executor.

O hook de pre-commit executa o gate do baseline com `-Staged`: ele compara as
suítes e o baseline no índice do commit, portanto uma edição de suíte ou do
baseline que não foi preparada para o commit não reprova nem aprova o commit.

`framework/runner/modules/suite-baseline.json` é essa referência e é versionado. Registre novamente
todas as linhas com `-UpdateBaseline` apenas a partir de uma execução completa aprovada, como uma alteração
deliberada e revisada. A atualização recusa suítes perdidas, contagens de teste menores e novas
omissões; remoções deliberadas ou permissões para omitir exigem uma edição separada e revisada.

Uma linha do baseline contém `total`, `skipped` e `seconds` do hospedeiro que a registrou,
além de dois campos opcionais editados manualmente em uma alteração revisada e mantidos por uma
atualização. `platformTotal` (por exemplo, `{ "macos": 6 }`) é a contagem de testes que
uma plataforma precisa alcançar quando difere de `total`: uma suíte que define
alguns de seus blocos `Describe` apenas no Windows ou apenas no Linux tem menos testes
em outras plataformas, e uma única contagem fixa faria todas as execuções completas falharem na plataforma com
menos testes. Uma plataforma sem entrada precisa atingir `total`, e uma atualização em outra
plataforma nunca reduz o `total` dessa linha. `timeoutSeconds` dá a uma suíte um
limite próprio, quando ela leva várias vezes mais tempo em um hospedeiro lento do que seu
custo registrado mais a margem de 300 s permite; ele só pode elevar o limite.
`framework/tools/Test-SuiteBaseline.ps1` recusa um valor malformado em qualquer um dos campos.

Para registrar suítes recém-adicionadas sem atualizar linhas históricas, execute:

```powershell
pwsh -NoProfile -File framework/tools/Invoke-TestSuite.ps1 -RegisterNewSuites
```

O registro executa **todas** as suítes descobertas ausentes do baseline e
exige evidências NUnit de aprovação sem testes omitidos. Preserva todas as linhas existentes,
permissões de omissão e o carimbo de data/hora histórico da execução completa, e registra separadamente o
carimbo de data/hora do registro e os hashes dos arquivos-fonte das novas suítes. Recusa
suítes removidas e alterações na descoberta, nos arquivos-fonte das novas suítes ou no baseline
durante a execução. Filtros e `-UpdateBaseline` não podem ser combinados com esse
modo. Revise e coloque em staging o baseline resultante junto com as novas suítes.

O registro não afirma que houve aprovação de uma execução completa: as suítes existentes não são executadas novamente,
e suas falhas ou perdas de testes ainda fazem uma execução completa normal falhar.

`framework/tools/Invoke-GoTest.ps1` aplica a mesma ideia aos serviços de extensão: `go
build`, `go vet` e `go test` por módulo, descobertos pela busca de `go.mod`.

<a id="42d38664-0026"></a>

### Por que as pastas temporárias das suítes têm esta forma

As pastas temporárias por suíte descritas acima decorrem destas restrições:

- **Isolamento.** Todos os processos que uma suíte inicia herdam sua pasta por
  `TMPDIR` (Unix), `TMP` e `TEMP` (Windows) e `YURUNA_TEST_TEMP_ROOT`, de modo que
  um teste que deixa um arquivo para trás, um processo filho encerrado no meio de
  uma gravação e o próprio `TestDrive` do Pester gravam em uma pasta que a
  execução remove.
- **Mantidas até o fim da execução.** Uma montagem do cygwin mantém o `TMP` do
  primeiro processo cygwin que é iniciado. Remover a pasta de uma suíte quando seu
  worker termina, mesmo depois de um encerramento por tempo limite ou por
  cancelamento, deixaria `/tmp` inexistente para todos os processos bash
  iniciados depois na execução; por isso, somente a pasta principal é removida,
  quando a execução termina.
- **Um caminho curto.** O runtime do .NET coloca seus soquetes na pasta
  temporária, e o caminho de um soquete Unix é limitado a cerca de 104 bytes no
  macOS; por isso, a pasta principal fica diretamente na pasta temporária do
  sistema (`/tmp` ou `/private/tmp`), e não na pasta temporária mais longa do
  usuário.
- **Sem pontos de diagnóstico.** `DOTNET_EnableDiagnostics=0` impede que todo
  processo filho do .NET crie os FIFOs de depurador e o soquete de diagnóstico.
  Ninguém anexa um depurador a um worker de suíte, e um processo encerrado à
  força os deixaria para trás.

<a id="42d38664-000c"></a>

<a id="one-assertion-vocabulary"></a>

## Um único vocabulário de asserções

As suítes importam [`Test.Assert.psm1`](../../framework/runner/modules/Test.Assert.psm1), em vez de
declarar seus próprios auxiliares -- `Assert-True/False/Equal/StringEqual/NotEqual/
Null/NotNull/Match/Throw/NoFinding`, além de `Get-YurunaTestRepoRoot`,
`New-YurunaTestTempDir` e os carregadores AST. `Test.SuiteHelperAdoption.Tests.ps1`
faz falhar uma suíte que redeclara qualquer um deles; sem essa proteção, a contagem cresceu de
234 para 296 definições feitas manualmente, com três significados mutuamente incompatíveis para
`Assert-Equal`.

Um repositório git de fixture vem de `New-YurunaTestGitRepository` (e um clone
recebe `Set-YurunaTestGitIdentity`): uma identidade fixa, assinatura de commits e
tags desligada, nenhuma conversão de fim de linha e hooks apontados para um
diretório vazio, tudo na configuração do próprio repositório, com um primeiro
commit semeado opcional (`-File`, ou `-AddExisting` para o que o diretório já
contém), um `origin` opcional (`-Remote`) e as falhas do git lançadas em vez de
descartadas. As chamadas git de fixture passam por `Invoke-YurunaTestGit`, que
lança uma exceção com a saída do git quando ele falha e devolve suas linhas; uma
suíte pode manter seu próprio nome `Invoke-*Git` como um wrapper. Os canais
`$global:__Yuruna*` que os pontos de entrada publicam (ID do hospedeiro, id da
execução, pasta do ciclo, arquivo de log, início do ciclo) só mudam por
`Save-YurunaTestGlobal`, `Set-YurunaTestGlobal` e `Restore-YurunaTestGlobal`,
que distinguem um canal ausente de um que contém `$null`. Uma entrada do
ambiente do processo que um teste altera é salva com `Save-YurunaTestEnvironment`
e restaurada com `Restore-YurunaTestEnvironment`, que remove uma entrada que
estava ausente e mantém vazia uma entrada vazia; as cópias feitas à mão apagavam
a entrada ou descartavam o valor externo, de modo que sete suítes deixavam
`YURUNA_RUNTIME_DIR`, e uma `YURUNA_LOG_DIR`, apontando para uma pasta de fixture
ou sem valor para o que rodasse em seguida no processo. Um teste cujo objeto
define entradas que ele não consegue nomear de antemão salva todas com `-All` e
restaura com `-RemoveOthers`, que também remove o que foi acrescentado. A regra
verifica uma restauração manual onde quer que a limpeza a alcance: no próprio
bloco `finally`, `AfterEach` ou `AfterAll` e em qualquer função local da suíte
que esse bloco chame, tanto na forma de lista `Remove-Item Env:A, Env:B` quanto
na forma individual. Ela também exige que cada entrada definida pela suíte
com um nome literal seja coberta por `Save-YurunaTestEnvironment` com esse nome
(ou com `-All`), pois uma entrada definida e nunca restaurada vaza para o que
for executado depois no processo. Uma pasta de fixture com nome único vem de
`New-YurunaTestTempDir` e é removida com
`Remove-YurunaTestTempDir`; um arquivo ou um caminho que ainda não pode existir
fica dentro de uma pasta assim. Um listener de loopback vem de
`New-YurunaTestTcpListener` (em todos os endereços com `-AnyAddress`, sem iniciar
com `-NoStart`), uma porta em que nada escuta vem de `Get-YurunaTestFreePort`,
duas pontas conectadas vêm de `New-YurunaTestSocketPair`, e um substituto HTTP
vem de `Start-YurunaTestHttpResponder`: respostas roteirizadas
(`New-YurunaTestHttpReply`) em ordem ou por padrão da requisição, cada requisição
lida por inteiro, opcionalmente mantida aberta para o prazo de um cliente, e
devolvidas por `Stop-YurunaTestHttpResponder`. A mesma proteção faz falhar uma
suíte que define um `user.email` à mão, mantém um executor git que roda o git
por conta própria, grava um desses globais à mão fora de um runspace próprio,
restaura à mão uma entrada do ambiente do processo em uma finalização, junta a
pasta temporária com um nome GUID ou aleatório, ou abre um listener ou aceita
uma conexão por conta própria; uma suíte cujo listener é o objeto dos seus
testes fica listada com o motivo.

As funções `Get-YurunaTestFileAst` e `Get-YurunaTestSourceText` leem
`framework/host/<driver>/modules/Yuruna.Host.psm1` como um driver completo. Cada parte
substitui a instrução que a carrega. O módulo
[`Test.DriverSource.psm1`](../../framework/runner/modules/Test.DriverSource.psm1) lista os
arquivos, extrai uma função de seu arquivo de origem e lê qualquer caminho da mesma forma.
Os testes leem o driver completo, portanto o código pode mudar entre a raiz e suas partes.

Os scripts `Start-StashVM.ps1`, `Start-PoolControlVM.ps1` e `Start-DownloadAgentVM.ps1`
executam `operate/service/Start-ExtensionService.ps1`. Esse script compartilhado executa o
script de prontidão aplicável, `Invoke-*Service.ps1`. O módulo
[`Test.ServiceStartSource.psm1`](../../framework/runner/modules/Test.ServiceStartSource.psm1)
insere o código do serviço onde o script compartilhado o carrega. Os testes podem então
ler um único texto ou árvore de sintaxe. Se o código mudar de arquivo, os testes da ordem
das chamadas e dos avisos continuam funcionando.

`Assert-Equal` compara **por valor**; `Assert-StringEqual` compara representações
em string. São exportações separadas porque de fato diferem -- em zeros
à esquerda, espaços em branco, representação de números de ponto flutuante, `$null` em relação a uma string vazia e, de forma mais
acentuada, em arrays, em que `-ne` filtra elemento por elemento, em vez de comparar, e por isso
RECUSA dois arrays idênticos. Eles NÃO se distinguem pelo rigor de tipo:
`1 -ne '1'` é falso nos dois.

<a id="42d38664-000d"></a>

<a id="self-healing-extension-points"></a>

## Pontos de extensão de autorrecuperação

A infraestrutura de testes expõe cinco registros que o operador, um projeto
ou um futuro laço de recuperação pode estender sem criar um fork do framework.
Cada um é enumerado na inicialização pela [matriz de capacidades](#42d38664-000f);
quatro dos cinco compartilham a primitiva
[`New-YurunaRegistry`](../../framework/runner/modules/Test.Registry.psm1)
e são expostos por `Get-YurunaRegistryDirectory`.
`New-YurunaRegistry -Name '<DomainName>'` retorna uma
hashtable de conjunto de closures (scriptblocks `Register` / `Get` / `Has` / `GetMatrix` / `Clear`
) que fecha sobre um armazenamento compartilhado ancorado em
`$global:__YurunaRegistry__<DomainName>`, para que uma reimportação com `-Force` do
módulo chamador não descarte entradas já registradas. Os módulos de domínio
envolvem o conjunto com seus próprios nomes `Register-*`/`Get-*`; a
primitiva permanece genérica, para que registros futuros por ciclo possam
reutilizá-la.

O registro de provedores de credenciais para login de componentes mantém sua própria tabela global, `$global:YurunaCredentialProviders`.
O módulo [`framework/automation/Yuruna.CredentialProvider.psm1`](../../framework/automation/Yuruna.CredentialProvider.psm1)
implementa esse registro fora de `framework/runner/`.
Por isso, `Get-YurunaRegistryDirectory` não o lista.

- [Provedores OCR](../ocr.md) -- `Register-OcrProvider`
- [Registro de E/S do hospedeiro](../host-io.md) -- `Register-HostIOProvider`
- Ações de sequência -- `Register-SequenceAction` (consulte
  [`Test.Action.psm1`](../../framework/runner/modules/Test.Action.psm1))
- [Login de registro de componentes](../authentication.md#component-registry-login) -- `Register-CredentialProvider`
- [Registro de condições do hospedeiro](#host-condition-registry) -- `Register-HostConditionProvider`

Além do [despachante de remediação](../failure-schema.md#remediation-dispatcher) (`Register-RecoveryHandler`,
classe de falha para recomendação) e da
[API de extensões](../extensions-api.md) baseada em arquivos em
`framework/runner/extension/<area>/` para autenticação, transportes de notificação
e análise de logs do proxy de cache.

[`Test.LabHealth.psm1`](../../framework/runner/modules/Test.LabHealth.psm1) usa os
manifestos `service:` de `framework/runner/extension/<area>/` para selecionar as sondagens
de disponibilidade do laboratório. Cada área que declara uma `healthPort` recebe uma
verificação automática. Não é necessário fazer um registro nem alterar o framework.

O ciclo de vida do executor é observável pela
[máquina de estados do executor](../runner-outer-loop.md#runner-state-machine) (`Set-RunnerState` em cada
limite de ciclo; eventos NDJSON `runner_state_transition`). O
laço do executor externo e seu watchdog de heartbeat estão divididos
em [Test.OuterRunner](../runner-outer-loop.md) e
[Test.RunnerWatchdog](../runner-outer-loop.md#module-testrunnerwatchdog), para que os dois possam ser testados unitariamente
independentemente do script de ponto de entrada.

A renderização de seeds do cloud-init passa pelo
[pipeline de modelos cloud-init](../vmconfig.md#how-user-data-is-rendered) -- base compartilhada
+ sobreposição por hospedeiro + proteção de placeholders.

<a id="42d38664-000e"></a>

<a id="sequence-engine-layering"></a>

## Camadas do motor de sequências

Três módulos compartilham a interface do motor de sequências:

- `Test.Action.psm1` -- a primitiva de registro
  (`Register-SequenceAction`, FailureLabel + metadados de capacidade por verbo).
- `Test.SequenceHandler.psm1` -- o catálogo de scriptblocks Handler dos verbos
  integrados. Adicionar um verbo exige uma edição local aqui, sem concentrar
  conflitos de mesclagem no motor. Cada handler deste módulo se comunica com o
  motor pela hashtable `$Context`, pelo armazenamento compartilhado
  `Test.SequenceFailureState` e pelas exportações padrão de `Yuruna.Host` /
  `Test.Ssh` / `Test.Extension` / `Test.Log`. Esse catálogo inclui os manipuladores
  com estado `retry` e `recoverFromSnapshot`.
- `Test.SequenceEngine.psm1` -- o controlador do motor. Ele executa o laço de
  etapas e fornece o callback recursivo `InvokeStepBlock` por `$Context`.
  Ambos os módulos leem e gravam um único armazenamento compartilhado de slots
  de falha, permitindo que os manipuladores coordenem novas tentativas e
  recuperação sem ramificações por verbo no motor.
  `Invoke-Sequence` também executa uma definição em memória (`-Definition`)
  contra uma tabela de variáveis do chamador (`-VariableScope`), que é como
  uma sessão de carga de trabalho executa um passo de cada vez.

<a id="42d38664-000f"></a>

<a id="capability-matrix-and-cycle-plan-gate"></a>

<a id="matriz-de-capacidades-e-barreira-do-plano-de-ciclo"></a>

## Matriz de capacidades e verificações do plano do ciclo

No início de cada ciclo, o executor interno publica um único banner que informa
o que o ambiente de testes pode fazer no hospedeiro atual -- quais motores OCR
estão disponíveis, quais ações de E/S do hospedeiro estão conectadas e quais
extensões estão ativas em cada área. A mesma matriz é cruzada com o plano de
sequências de cada ciclo: ciclos que referenciam uma ação de E/S do hospedeiro
não implementada, ou uma etapa cujo handler executa um comando que este
hospedeiro não tem, falham antes que qualquer VM seja acessada, com uma mensagem
que identifica o backend ou o comando ausente, em vez de falhar mais tarde dentro
de uma etapa com "Unknown host: ..." ou com um comando que não consegue iniciar.

Implementação:
[`framework/runner/modules/Test.Capability.psm1`](../../framework/runner/modules/Test.Capability.psm1).
Expõe três registros subjacentes:
[provedores OCR](../ocr.md),
[provedores de E/S do hospedeiro](../host-io.md) e
[áreas de extensão](extensions-api.md).

<a id="42d38664-0010"></a>

<a id="the-banner"></a>

### O banner

```
---------------------------------------------------------
Yuruna capability matrix (host.windows.hyper-v)
---------------------------------------------------------
  Host I/O:   Send-VMClick, Send-VMKey, Send-VMText
  OCR:        winrt, tesseract
  Recovery:   VNC reconnect (built-in (clear cached handle)), screenshot (legacy capture)
  Extensions:
    authentication         default
    caching-proxy-parser-service   default
    notification           default
---------------------------------------------------------
```

É impresso uma vez por ciclo, logo após o sucesso de `Resolve-CyclePlan`. Entra
no log HTML de cada ciclo pelo fluxo Information, para que quem analisa uma
falha veja o que estava conectado no início do ciclo sem precisar executá-lo novamente.

<a id="42d38664-0011"></a>

<a id="the-cycle-plan-gate"></a>

<a id="a-barreira-do-plano-de-ciclo"></a>

### Verificações do plano do ciclo

Depois de imprimir o banner, o executor interno chama
`Test-CyclePlanCapabilityFromPlan`, que:

1. Percorre cada sequência do plano de ciclo (incluindo blocos `retry`
   aninhados) e coleta os verbos de ação usados e as etapas que os usam.
2. Para cada verbo, consulta seus requisitos por meio de
   [`Test.Action\Get-SequenceActionRequirementMap`](../../framework/runner/modules/Test.Action.psm1) --
   cada verbo declara quais ações de E/S do hospedeiro precisa, quais comandos
   do hospedeiro seu handler executa, quais motores de OCR seu handler chama
   pelo nome e se OCR é necessário.
3. Cruza os requisitos com as matrizes ativas de
   `Test.HostIO`/`Test.OcrEngine` e procura cada comando do hospedeiro da mesma
   forma que os handlers o iniciam (`Get-Command -CommandType Application`; no
   Windows, `ssh` é o `ssh.exe` do cliente OpenSSH). O comando em si nunca é
   executado. Cada motor de OCR que um handler chama pelo nome é consultado em
   `Test-OcrProviderAvailable`, que também encontra uma instalação do Tesseract
   fora do `PATH`; o fato de outro provedor estar habilitado não responde por
   ele.

Quando uma ação de E/S do hospedeiro exigida está ausente, o ciclo é abortado com:

```
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
  CAPABILITY GATE FAILED -- cycle aborted on 'host.your.new.host'.
  Sequences reference host I/O actions this host has no backend for:
    - Send-VMClick
  Wire a backend via Register-HostIOProvider in Test.SequenceEngine.psm1,
  or drop the requiring action from the cycle's sequence YAMLs.
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
```

Se um motor OCR é exigido, mas nenhum provedor está habilitado+disponível,
é produzida a mensagem correspondente:

```
  Sequences require OCR but no OCR provider is enabled+available.
  Install tesseract or wire a per-host provider via Register-OcrProvider.
```

Uma etapa cujo handler executa um comando que este hospedeiro não tem identifica
o comando e todas as etapas que o executam, por sequência e número da etapa (o
número que um registro de falha traz):

```
  Sequences run host commands this host does not have:
    - ssh
        workload.guest.ubuntu.server.24.ssh, step 1: sshWaitReady
        workload.guest.ubuntu.server.24.ssh, step 2: sshExec
  Install the missing commands on this host, or drop the steps that run them from the cycle's sequence YAMLs.
```

Uma etapa cujo handler chama um motor de OCR que este hospedeiro não tem, como
uma etapa `tapOn` em um hospedeiro sem Tesseract, identifica da mesma forma o
motor e todas as etapas que precisam dele:

```
  Sequences locate text through OCR engines this host does not have:
    - tesseract
        workload.guest.ubuntu.server.24, step 2: tapOn
  Install the missing engine on this host, or drop the steps that need it from the cycle's sequence YAMLs.
```

O ciclo NÃO inicia uma VM após uma falha na barreira de capacidades;
`$GuestList` é esvaziado para que o laço por convidado execute zero iterações,
e o ciclo é finalizado com `$OverallPassed=false`. Isso incrementa
`ConsecutiveFailures` e dispara notificações no mesmo limite usado
para qualquer outra falha. O registro de falha é `plan_invalid`, da etapa
`Test-CyclePlanCapability`, e sua mensagem lista todas as lacunas que a barreira
encontrou, cada comando do hospedeiro ausente com as etapas que o executam e
cada motor de OCR ausente com as etapas que precisam dele.

<a id="42d38664-0012"></a>

<a id="unknown-verbs-are-warnings-not-failures"></a>

<a id="verbos-desconhecidos-geram-avisos-não-falhas"></a>

### Ações desconhecidas geram avisos

Quando uma sequência referencia um verbo não registrado em
`Test.Action`, a barreira emite um `Write-Warning` que lista os
verbos desconhecidos, mas NÃO aborta o ciclo. O switch de ações do motor em
[`Test.SequenceEngine.psm1`](../../framework/runner/modules/Test.SequenceEngine.psm1)
lança uma exceção em tempo de execução; o aviso revela o erro de digitação /
novo verbo em desenvolvimento antes do caminho lento.

<a id="42d38664-0013"></a>

<a id="whats-in-the-requirements-table"></a>

### Conteúdo da tabela de requisitos

Atualmente (consulte as chamadas a `Register-SequenceAction` em
[`Test.SequenceHandler.psm1`](../../framework/runner/modules/Test.SequenceHandler.psm1) e
[`Test.WebHandler.psm1`](../../framework/runner/modules/Test.WebHandler.psm1)):

| Verbo                    | HostIO exigido            | Comandos do hospedeiro | OCR exigido  |
|--------------------------|---------------------------|------------------------|--------------|
| `pressKey`               | `Send-VMKey`                | _(nenhum)_             | não          |
| `inputText`              | `Send-VMText`               | _(nenhum)_             | não          |
| `typeTextAndPressEnter`      | `Send-VMText`, `Send-VMKey`   | _(nenhum)_             | não          |
| `tapOn`                  | `Send-VMClick`              | _(nenhum)_             | sim          |
| `waitForText`            | _(nenhum)_                | _(nenhum)_             | sim          |
| `waitForTextWithNudge`   | `Send-VMKey`                | _(nenhum)_             | sim          |
| `waitForAndEnter`        | `Send-VMText`, `Send-VMKey`   | _(nenhum)_             | sim          |
| `passwdPrompt`           | `Send-VMText`, `Send-VMKey`   | _(nenhum)_             | sim          |
| `fetchAndExecute`        | `Send-VMText`, `Send-VMKey`   | _(nenhum)_             | sim          |
| `networkRelease`         | `Send-VMText`, `Send-VMKey`   | _(nenhum)_             | não          |
| `sshExec` / `sshFetchAndExecute` / `sshWaitReady` | _(nenhum)_ | `ssh`, `ssh-keygen` | não |
| `webOpen` / `webClick` / `webFill` / `webSelect` / `webPress` / `webExpect` / `webClose` | _(nenhum)_ | `ssh`, `ssh-keygen` | não |
| `startVM` / `stopVM` / `saveDiskSnapshot` / `loadDiskSnapshot` / `saveGuestClockSnapshot` / `saveSystemDiagnostic` / `takeScreenshot` / `breakpoint` / `callExtension` / `recoverFromSnapshot` / `retry` / `waitForSeconds` | _(nenhum)_ | _(nenhum)_ | não |

Os verbos ssh executam `ssh-keygen` por meio da verificação da chave do ambiente
de testes na primeira chamada ssh de cada processo do executor.
`fetchAndExecute` e `saveSystemDiagnostic` usam ssh quando o hospedeiro o tem,
mas não precisam dele: o primeiro digita seu comando no console, e a sequência
de tentativas de diagnóstico do segundo continua sem ele.

`tapOn` também precisa do próprio Tesseract, quaisquer que sejam os provedores
de OCR habilitados: ele localiza palavras apenas com o Tesseract e declara
`-OcrEngineRequirement @('tesseract')`, de modo que a barreira recusa um plano
que clica em um hospedeiro sem ele.

Adicionar um novo verbo exige uma chamada a `Register-SequenceAction` que
declare suas capacidades -- a barreira o reconhece no próximo ciclo.

<a id="42d38664-0014"></a>

<a id="guest-coverage-caveats"></a>

### Ressalvas sobre a cobertura de convidados

A Apple permite a virtualização do **macOS 26** apenas em um hospedeiro macOS. O único
diretório do convidado é `framework/host/macos.utm/guest.macos.26/`. O framework omite
intencionalmente `framework/host/windows.hyper-v/guest.macos.26/` e
`framework/host/ubuntu.kvm/guest.macos.26/`. Em outros hospedeiros, o planejador não
encontra o diretório de `guest.macos.26` e recusa o plano antes de executar qualquer
etapa.

<a id="42d38664-0015"></a>

<a id="calling-the-matrix-outside-a-cycle"></a>

### Consulta da matriz fora de um ciclo

A matriz pode ser consultada programaticamente:

```
Import-Module framework/runner/modules/Test.Capability.psm1 -Global -Force
Import-Module framework/runner/modules/Test.SequenceEngine.psm1 -Global -Force   # populates the registries

$matrix = Get-HostCapabilityMatrix -HostPlatform 'host.windows.hyper-v'
$matrix.hostIO        # @('Send-VMKey','Send-VMText','Send-VMClick')
$matrix.ocr           # @('winrt','tesseract')
$matrix.extensions    # ordered dict: area -> [active...]
```

Usada por futuras verificações de saúde, testes básicos de CI e pelo futuro
endpoint `/control/capability` no serviço do hospedeiro.

<a id="42d38664-0016"></a>

<a id="host-condition-registry"></a>

## Registro de condições do hospedeiro

Cada plataforma de hospedeiro compatível (Windows Hyper-V, macOS UTM, Ubuntu KVM)
expõe o mesmo contrato de três métodos:

- `Set-<Platform>HostConditionSet` -- aplica as configurações de que o
  executor não supervisionado precisa (tempo limite da tela, bloqueio de tela,
  cache do sudo, associação ao grupo libvirt, ...). Chamado por `Enable-TestAutomation.ps1`.
- `Assert-<Platform>HostConditionSet` -- condiciona cada ciclo à
  permanência dessas configurações em vigor.
- `Test-<Platform>HostMinimum` -- verificação rápida para auxiliares pontuais
  do operador (`Remove-TestVM.ps1`, `Remove-OrphanedVMArtifact.ps1`,
  ...) em que o Assert completo indicaria um falso positivo durante
  a manutenção interativa.

O módulo
[`framework/runner/modules/Test.HostCondition.psm1`](../../framework/runner/modules/Test.HostCondition.psm1)
contém o registro. Ele importa cada módulo de plataforma
([`.Mac`](../../framework/runner/modules/Test.HostCondition.Mac.psm1),
[`.Windows`](../../framework/runner/modules/Test.HostCondition.Windows.psm1),
[`.Linux`](../../framework/runner/modules/Test.HostCondition.Linux.psm1)) com
`-Global -Force` para reexportar os nomes das funções. Cada módulo exporta as três funções
correspondentes e auxiliares para sua plataforma. Os auxiliares tratam das permissões TCC
no macOS, regras de firewall no Windows e diagnósticos de libvirt no Linux. O módulo
`Test.HostDetection.psm1` identifica os hospedeiros e determina os nomes das VMs.

O registro substitui cadeias paralelas de despacho por hospedeiro: o despacho
inline exige duas edições em dois arquivos para cada novo hospedeiro; o registro
exige uma chamada a `Register-HostConditionProvider`. Os chamadores mantêm
`Import-Module Test.HostCondition` e resolvem os nomes como antes.

<a id="42d38664-0017"></a>

<a id="public-surface"></a>

### Interface pública

| Função | Usada por |
|---|---|
| `Register-HostConditionProvider -HostPlatform -Assert -AssertMinimum [-RequiresElevation] [-Display] [-DisplayTeardown] [-ClockSync] [-NetworkHealth] [-MetricsExporter] [-Failure]` | Carregador da fachada; plugins externos de hospedeiro |
| `Get-HostConditionProvider -HostPlatform` | Despachadores; introspecção |
| `Get-HostConditionProviderMatrix` | Matriz de capacidades na inicialização |
| `Clear-HostConditionProvider` | Somente testes |
| `Get-HostConditionVerdict -HostPlatform` | Preâmbulo e barreira por ciclo do executor interno: `Passed`, a `Condition` recusada e `Detail`, a `FailureClass` e a `Message` do registro de falha |
| `Assert-HostConditionSet -HostPlatform` | Apenas o `Passed` do veredito (`Debug-TestSequence`) |
| `Get-HostClockSkew` / `Get-HostClockSkewLimitSeconds` | Medição do relógio do hospedeiro (NTP direto por UDP) |
| `Write-HostClockDriftWarning -HostPlatform` | `Assert` de cada plataforma -- mede uma vez por processo e avisa |
| `Reset-HostClockReport` | Somente testes (rearma a trava que permite uma execução por processo) |
| `Sync-HostClock -HostPlatform` | Oferta de correção de `Test-RunnerConfig`; `Enable-TestAutomation.ps1` -- nunca um ciclo em execução |
| `Test-ElevationRequired -HostPlatform` | Auxiliares de limpeza ([`Test.HostDetection`](../../framework/runner/modules/Test.HostDetection.psm1)) |
| `Test-HostRequirement -HostPlatform [-Quiet]` | Auxiliares pontuais do operador ([`Test.HostDetection`](../../framework/runner/modules/Test.HostDetection.psm1)) |

<a id="42d38664-0018"></a>

<a id="provider-record-shape"></a>

### Estrutura do registro de provedor

Cada registro contém um dicionário ordenado de dez campos:

```
@{
    HostPlatform          = 'host.windows.hyper-v'
    Assert            = { param([string]$HostPlatform) ... [bool] }
    AssertMinimum     = { param() ... [bool] }
    RequiresElevation = $true   # consumed by Test-ElevationRequired
    Display           = { param() ... }   # optional: per-cycle display-surface ensure (e.g. attach a virtual monitor on headless Hyper-V); $null when unneeded. Invoked by Initialize-HostDisplay.
    DisplayTeardown   = { param() ... }   # optional inverse: tear the surface down; $null when unneeded. Invoked by Remove-HostDisplay.
    ClockSync         = { param() ... @{ Succeeded; Message } }   # optional: put this host's clock back under NTP discipline. Invoked by Sync-HostClock from the operator-facing paths only -- it needs privileges an unattended cycle cannot obtain.
    NetworkHealth     = { param([string]$HostPlatform) ... }   # optional: can this host still put a guest on a working network? $null for a host with no way to answer. Invoked by Get-HostGuestNetworkHealth.
    MetricsExporter   = { param() ... @{ Status; Reason } }   # optional: per-cycle convergence of this host's metrics exporter; $null for a host where that repair would have to ask for its privilege. Invoked by Initialize-HostMetricsExporter.
    Failure           = { param() ... @{ Condition; Detail } }   # optional: the condition the last Assert refused on, $null after a pass. Read by Get-HostConditionVerdict; a refusal it cannot attribute is filed as 'unnamed'.
}
```

`Assert` recebe `-HostPlatform` e pode ser chamado várias vezes por ciclo. Suas
sondagens são limitadas, e uma sondagem que não conseguiu responder é uma recusa
que nomeia a sondagem, nunca uma aprovação: o registro de falha de um ciclo
recusado traz a condição (`elevation` é registrada como `elevation_required`, e
qualquer outra condição como `unknown`, já que nenhuma é corrigida por uma nova
tentativa não assistida). `AssertMinimum` é mais leve que
`Assert` (sem verificações de tempo limite da tela / bloqueio de tela /
concessões TCC), para auxiliares de limpeza que legitimamente são executados
durante a manutenção interativa.

<a id="42d38664-0019"></a>

<a id="three-platforms-today"></a>

### As três plataformas atuais

| HostPlatform | RequiresElevation | Condições exigidas por `Assert` | `ClockSync` |
|---|---|---|---|
| `host.windows.hyper-v` | `$true` | Elevação de Administrador, serviço vmms, tempo limite da tela, tela de bloqueio | W32Time -> Automático + iniciado + `w32tm /resync /force` |
| `host.macos.utm` | `$false` | Concessões TCC de Acessibilidade + Gravação de Tela, repouso da tela, bloqueio de tela | `systemsetup -setusingnetworktime on` + `sntp -sS` |
| `host.ubuntu.kvm` | `$false` | `/dev/kvm` presente, libvirtd ativo, ida e volta de virsh, conjunto de grupos do shell atual inclui `libvirt` | `timedatectl set-ntp true` + ajuste imediato do daemon ativo |

Todo `Assert` também informa o relógio do hospedeiro, mas nunca o usa como
condição para prosseguir -- veja abaixo.

O diagnóstico do `Assert` do Linux distingue "kvm missing" de
"libvirtd down", de "stale group set" e de "not in libvirt group at
all", para que o operador receba etapas que possa executar, em vez de uma
mensagem genérica "permission denied".

<a id="42d38664-001a"></a>

<a id="the-host-clock"></a>

### O relógio do hospedeiro

Cada hipervisor aqui inicializa o relógio do convidado a partir do hospedeiro
ao ligá-lo; portanto, um hospedeiro cujo relógio se desviou inicia todas as VMs
com o mesmo erro -- e o cliente NTP do próprio convidado o ajusta para a hora
real segundos após a inicialização, em meio ao que esse convidado estiver
iniciando. Um convidado Kubernetes sobrevive a esse ajuste parecendo saudável
em todos os aspectos, exceto naquele que importa: pods `Running`, mas nunca
`Ready` (seus timestamps de status ficam no futuro, então `kubectl` mostra a
idade como `<invalid>`), Services sem endpoints, todos os NodePort recusando
conexões, enquanto um `curl` direto ao IP do pod responde `200`. Nada nesse
cenário aponta para um relógio.

Um ciclo informa o relógio; somente um operador o corrige. A correção de cada
plataforma é uma chamada privilegiada -- Administrador ou uma credencial sudo
que ninguém está presente para digitar --, portanto um laço não supervisionado
não pode executá-la nem parar para perguntar, e um hospedeiro que recusasse
ciclos por causa do relógio não executaria nenhum até alguém perceber.

| Nível | O que acontece |
|-------|--------------|
| `Write-HostClockDriftWarning`, no `Assert` de cada plataforma | Mede **uma vez por processo** (um processo novo executa cada ciclo, portanto uma vez por ciclo) e avisa quando ultrapassa `Get-HostClockSkewLimitSeconds` (120s), explicando o sintoma. O ciclo continua. Um relógio **impossível de medir** não gera mensagem -- um laboratório isolado não tem rota para um servidor de horário e é uma implantação normal. |
| `Test-RunnerConfig.ps1` | Informa o desvio e oferece a correção -- somente a um console que pode responder. A aceitação prepara o cache de credenciais sudo (`Initialize-SudoCache`) antes de `Sync-HostClock`, porque a sincronização de todas as plataformas usa `sudo -n` e, sem isso, falharia mesmo após a resposta recém-dada. |
| `Set-*HostConditionSet` / `Enable-TestAutomation.ps1` | A correção duradoura: habilitar o serviço de horário da plataforma para mantê-lo sincronizado. |

`Get-HostClockSkew` fala NTP diretamente por UDP em vez de invocar o cliente de
horário da plataforma: em um hospedeiro com desvio, esse cliente geralmente está
quebrado ou ausente, sua saída é localizada e seus tempos limite não podem ser
escolhidos por nós. Retorna `$null` -- nunca `0` -- quando nada responde, para
que "unreachable network" nunca seja confundido com "disciplined clock".

<a id="42d38664-001b"></a>

<a id="registry-shape"></a>

### Estrutura do registro

A fachada chama
[`New-YurunaRegistry -Name 'HostCondition' -AnchorVar
'YurunaHostConditionProviders'`](../../framework/runner/modules/Test.Registry.psm1)
e expõe wrappers finos em torno de `Register` / `Get` / `GetMatrix` /
`Clear`. As entradas de provedores sobrevivem às reimportações da fachada
com `-Force` porque o armazenamento subjacente fica ancorado em
`$global:YurunaHostConditionProviders` -- o mesmo padrão de proteção contra
remoção usado por `Test.HostIO`, `Test.Action` e `Test.CredentialProvider`.
Portanto, `Assert-HostConditionSet`, `Test-ElevationRequired` e
`Test-HostRequirement` são consultas puras ao registro.

<a id="42d38664-001c"></a>

<a id="adding-a-new-host"></a>

### Adição de um novo hospedeiro

1. Implemente as três funções para sua plataforma:
   - `Set-<Platform>HostConditionSet -HostPlatform <id>`
   - `Assert-<Platform>HostConditionSet -HostPlatform <id>`
   - `Test-<Platform>HostMinimum`
2. Adicione um módulo irmão em `framework/runner/modules/Test.HostCondition.<Platform>.psm1`
   e exporte o trio.
3. Adicione o módulo irmão ao bloco `Import-Module` da fachada; adicione a linha
   `Register-IfAvailable` que lista o novo HostPlatform + nomes de funções +
   `RequiresElevation`. Adicione `-ClockSyncFn` apontando para um
   `Sync-<Platform>HostClock` que retorne `@{ Succeeded; Message }`
   -- sem ele, a plataforma informa um relógio com desvio, mas não oferece ao
   operador uma forma de corrigi-lo.
4. Adicione o token `HostPlatform` correspondente à descoberta `Get-HostPlatform` de
   [`Test.HostDetection`](../../framework/runner/modules/Test.HostDetection.psm1)
   para que a nova plataforma possa ser detectada.
5. Forneça um driver de hospedeiro em
   `framework/host/<short>/modules/Yuruna.Host.psm1`
   que corresponda ao contrato de `Yuruna.Host` (`New-YurunaVM`, `Start-YurunaVM`,
   `Stop-YurunaVM`, `Remove-YurunaVM`, `Get-VMState`, ...).
6. A matriz de capacidades da inicialização reconhece a nova entrada
   automaticamente.

Registros relacionados: [Login no registro de componentes](../authentication.md#component-registry-login)
-- o mesmo padrão de âncora global protegido contra remoção, implementado
manualmente em vez de usar `New-YurunaRegistry`; [Registro de E/S do hospedeiro](../host-io.md)
-- o registro mais antigo de dois níveis que estabeleceu o padrão. Análises
detalhadas por plataforma: [Hospedeiro macOS](../host-macos.md), [Hospedeiro Hyper-V](../host-hyperv.md).

<a id="42d38664-001d"></a>

<a id="state-sidecars"></a>

## Arquivos auxiliares de estado

Todo arquivo auxiliar de estado do ambiente de testes (pidfile, arquivo JSON
auxiliar, marcador de runtime) passa pelo gravador atômico em
[`modules/Test.StateFile.psm1`](../../framework/runner/modules/Test.StateFile.psm1)
(`Write-YurunaStateFile`, `Write-YurunaStateFileJson`). O contrato:

1. Grave o conteúdo em `<Path>.<PID>-<GUID>.tmp` como UTF-8 (sem BOM por
   padrão; `-WithBom` para scripts PowerShell que precisam atender a
   `PSUseBOMForUnicodeEncodedFile`).
2. Use `[System.IO.File]::Move(<tmp>, <Path>, $true)` -- operação atômica em
   NTFS / ext4 / APFS no mesmo volume, uma única chamada de sistema de renomeação.
3. Retorne `$true` em caso de sucesso, `$false` em caso de falha. O próprio
   auxiliar é silencioso -- chamadores de alta frequência não inundam `Verbose`.
   Os chamadores registram a razão específica no ponto de chamada, se necessário.

Um leitor concorrente vê o arquivo anterior (se existir) ou o novo arquivo
completo -- nunca uma gravação parcial; portanto, a varredura de recuperação
na inicialização pode confiar em cada arquivo auxiliar que encontra no disco.

**Nome temporário exclusivo por gravador.** Um `$Path.tmp` fixo permite que
dois processos que gravam no mesmo destino (por exemplo, o executor e o serviço do hospedeiro, ambos descarregando `status.json`) renomeiem o arquivo temporário
parcialmente gravado do outro. `PID + GUID` mantém privado o arquivo temporário
de cada gravador; a renomeação para o caminho final permanece atômica. O sufixo
`.tmp` é preservado para que as regras de limpeza/ignorar `*.tmp` continuem correspondendo.

<a id="42d38664-001e"></a>

<a id="single-instance-locks"></a>

## Bloqueios de instância única

Vários processos do ambiente de testes devem ter no máximo uma instância por
diretório de runtime -- o beacon de endereço do hospedeiro, o encaminhador de
push do grupo e a replicação para o armazenamento do grupo. São usados dois formatos
de bloqueio, e cada detalhe de ambos impede uma falha que, de outro modo, seria silenciosa.

**Um handle mantido pelo SO, quando o kernel pode ser o bloqueio.** O beacon
abre seu arquivo de bloqueio com `FileShare::None` e mantém o handle aberto
durante toda a execução: um segundo beacon não pode abri-lo, e o kernel o libera
quando o processo morre -- inclusive quando é encerrado à força, sem executar
código de limpeza. Nada analisa o arquivo; seu conteúdo serve apenas para diagnóstico.

**Um registro de PID, quando um bloqueio obsoleto precisa poder ser retomado.**
O encaminhador e o processo de replicação criam o arquivo com `[System.IO.File]::Open` no modo
`CreateNew` -- uma criação pelo SO somente se não existir -- e registram o PID
do detentor junto com a hora de início do processo. A aquisição atômica é o que
torna seguros os iniciadores concorrentes: verificar e depois gravar falha
diante de um iniciador que lê o arquivo de zero bytes criado pelo vencedor,
mas ainda não preenchido, não consegue analisá-lo, conclui que o bloqueio está
obsoleto e o retoma.

**A identidade é PID E hora de início.** A verificação de atividade exige tanto
um PID ativo quanto uma hora de início correspondente, para que a reutilização
de PID pelo SO após uma falha não permita que um bloqueio obsoleto se passe por
um detentor em execução -- o que impediria para sempre o trabalho protegido,
sem nunca informar isso.

**A hora de início é registrada como ticks, nunca como timestamp formatado.**
`ConvertFrom-Json` materializa um campo ISO-8601 como `[datetime]`, e sua
renderização de volta para uma string produz um valor formatado pela cultura
(`08/11/2026 19:07:24`) que nunca pode ser igual ao formato de ida e volta `'o'`
em que foi gravado. Toda comparação diverge, toda inicialização considera
obsoleto um bloqueio ATIVO e o retoma, e a garantia de instância única desaparece
sem nada no log. Um número sobrevive à ida e volta sem alterações.

**Ocupe a posição antes do trabalho dispendioso.** O beacon adquire seu bloqueio
antes das importações de módulos que vêm a seguir: elas carregam o driver do
hospedeiro e levam segundos, e dois beacons iniciados com segundos de diferença
passariam pela verificação antes que qualquer um tivesse gravado algo.

**O local do bloqueio faz parte do projeto.** O bloqueio do armazenamento de
grupos é mantido pelo orquestrador, e não pelo script wrapper, porque o executor
chama a função diretamente e no mesmo processo -- um bloqueio mantido apenas
pelo script permitiria que uma movimentação no fim do ciclo disputasse com uma
replicação executada manualmente pelo script, com uma delas excluindo pastas
locais de onde a outra ainda está copiando.

<a id="42d38664-001f"></a>

<a id="statusjson-history-schema"></a>

## Esquema do histórico de status.json

O `guestSummary` de cada entrada do histórico é um `[ordered]@{}`, para que o
JSON preserve a ordem de `guestSequence`. Um `@{}` simples é uma `[hashtable]`
cuja enumeração é agrupada em buckets e arbitrária, o que embaralharia a ordem
dos indicadores na tabela "Recent cycles" do painel, mesmo que o ciclo tenha
sido executado na ordem correta.

Estrutura do valor por convidado (compatível com versões anteriores):

| Estrutura | Significado |
|-------|---------|
| `"pass"` / `"fail"` (string simples) | Linhas antigas do histórico, anteriores a `stepDurationsSeconds` / `failureArtifacts`. Painéis mais antigos ainda as renderizam. |
| `{ status, stepDurationsSeconds, [failureArtifacts], [errorMessage], [failureClass] }` | Forma atual. |

- `stepDurationsSeconds` é um mapa de segundos de tempo real por etapa, com
  uma entrada para cada etapa na lista de etapas do convidado (`New-YurunaVM`, `Start-YurunaVM`,
  `Invoke-GuestOSSequence`, `New-YurunaVM.Resource` e, opcionalmente, `Screenshots` /
  `Invoke-GuestWorkloadSequence`). Permite analisar tendências p50/p95 no histórico
  sem pesquisar os logs com grep.
- `failureArtifacts` está presente somente quando existe uma pasta de
  depuração, para manter compacto o conteúdo dos ciclos em que tudo passou.

O painel lê `.status` na forma de objeto e, como alternativa, usa o valor
inteiro como string, para que ambas as estruturas continuem sendo renderizadas.

Cada entrada do histórico também contém um array `sequenceSummary` --
`[{ name, status, folderUrl }]`, um elemento por sequência de test.runner.yml
executada pelo ciclo, na ordem da lista do executor. A tabela "Recent
cycles" do painel renderiza um botão por elemento, vinculando `folderUrl` à
pasta de resultados dessa sequência (a pasta por VM do convidado controlado
para uma sequência 1:1; a pasta do ciclo quando uma sequência abrange mais de
um convidado). `status` é o pior resultado entre os convidados da sequência
(`fail > running > pass > skipped > pending`). O campo é `[]` no caminho
legado de `guestSequence` (sem sequências) e está ausente das linhas gravadas
antes de sua existência; em ambos os casos, o painel recorre aos indicadores
por convidado de `guestSummary`.

Cada entrada do histórico também contém seu próprio snapshot de `gitCommits`,
para que uma linha gravada meses atrás ainda aponte para os commits corretos
do framework + projeto, mesmo que o executor tenha passado a usar uma nova URL
de repositório ou adicionado/removido um clone de projeto.

O evento NDJSON de abertura do ciclo contém o mesmo array `gitCommits`, para
que um consumidor que lê apenas o fluxo de eventos possa identificar as
revisões do framework e do projeto usadas por um ciclo sem buscar o status.json
do hospedeiro -- que, no momento da leitura do fluxo, descreve o ciclo em
execução naquele instante, e não aquele a que os eventos pertencem. Entrada do
framework primeiro, entrada do projeto em segundo, SHAs curtos, e a chave fica
totalmente ausente de um ciclo cujos commits não puderam ser resolvidos.
O mesmo evento contém `runnerPowerShellVersion`, o `$PSVersionTable.PSVersion`
do executor: uma atualização da Store ou do pacote pode substituir o
PowerShell do executor entre ciclos, e nada mais no fluxo registra qual versão
executou um ciclo.

<a id="42d38664-0020"></a>

<a id="host-service-port-orphan-resolution"></a>

## Resolução de processos órfãos na porta do Host-service

As verificações de pidfile em `Start-HostService.ps1` conhecem apenas o
último servidor que *nós* iniciamos. Um `pwsh` desacoplado anterior ainda pode
manter o HttpListener na porta configurada se uma execução anterior sobreviveu
ao fechamento do terminal ou se uma inicialização malsucedida sobrescreveu
`server.pid` com um PID que nunca chegou a funcionar. As novas inicializações
então terminam com:

```
Failed to listen on prefix 'http://*:<port>/' because it conflicts
with an existing registration on the machine.
```

O processo filho desacoplado registra isso em `$RuntimeDir/server.stderr` e sai,
então o script externo *parece* iniciar sem problemas enquanto nada atende;
e qualquer órfão associado a um diretório obsoleto de arquivos de controle
(`$StatusDir` ou `$StatusDir/track`, em vez de `$RuntimeDir`) continua gravando
ali, interrompendo silenciosamente os botões Pause / Cycle do painel.

Os erros explícitos do listener são gravados em `server.err`, separados da
saída stderr nativa do processo. Antes de uma inicialização autorizada, a
rotina de inicialização preserva três gerações de cada arquivo de erros
(`.previous.1` a `.previous.3`), mantendo no máximo o último 1 MiB por geração.
Uma inicialização rejeitada ou simultânea mantém os logs atuais intactos.

Os uploads de diagnósticos e logs do instalador são lidos de forma assíncrona,
em paralelo com as solicitações de verificação de saúde. Eles compartilham
um limite de quatro solicitações, têm um prazo de 30 segundos para a leitura
do corpo e mantêm os limites de tamanho de 5 MiB para diagnósticos e 4 MiB
para logs do instalador. Os uploads concluídos substituem os artefatos de
forma atômica; uploads com falha ou paralisados preservam o artefato existente.

`Resolve-PortOrphan` (em `framework/runner/modules/Test.PortOwner.psm1`) faz uma sondagem
com um `HttpListener` descartável. Se ela funcionar, a inicialização desacoplada
também funcionará. Caso contrário, identifica o proprietário real por meio
das ferramentas do SO (`netstat`/`Get-NetTcpConnection` no HTTP.sys do Windows,
`lsof` no Unix) e o encerra -- **somente** se for um processo `pwsh`
plausivelmente nosso. Proprietários desconhecidos (servidor de desenvolvimento,
outra ferramenta) recebem um erro claro, e a inicialização é interrompida.
Manter o auxiliar em `Test.PortOwner.psm1` torna o despacho reutilizável por
futuros chamadores (verificação de saúde, `Stop-HostService`,
`Test-CachingProxy`) sem carregar o módulo completo do serviço do hospedeiro.

<a id="42d38664-0021"></a>

<a id="host-service-port-and-the-host-firewall"></a>

## Porta do Host-service e firewall do hospedeiro

`Start-HostService` se associa a `http://*:<port>/` (todas as interfaces), mas
o firewall do hospedeiro descarta silenciosamente TCP de entrada nas interfaces
que não são de loopback, a menos que exista uma regra de permissão -- portanto,
localhost responde enquanto um cliente da LAN (o agregador do grupo, o
navegador de um operador) esgota o tempo limite. Um hospedeiro com essa lacuna
desaparece do painel de grupos e perde seu link direto para o extension-host.
`Test.HostServiceFirewall.psm1` centraliza a lógica de regras de permissão por SO,
usada TANTO na configuração elevada do hospedeiro feita uma única vez
(`Set-WindowsHostConditionSet` / `framework/host/ubuntu.kvm/Enable-TestAutomation.ps1`)
quanto na autocorreção de melhor esforço em cada início do host-service.
Gerenciados: Windows Defender Firewall (`New-NetFirewallRule`) e Linux ufw.
Informados, mas nunca alterados: nftables/iptables sem ufw e o firewall de
aplicativos do macOS (com escopo por aplicativo, não por porta -- a porta não
é bloqueada por padrão).

O mesmo auxiliar controla a porta do serviço de configuração (`configurationService.port`,
padrão 8443). Os convidados de serviço usam essa porta para obter a credencial do NAS de
`operate/service/Start-ConfigurationService.ps1`. No Ubuntu KVM,
`framework/host/ubuntu.kvm/Enable-TestAutomation.ps1` adiciona uma regra do ufw para a
porta usada ao lado da regra da porta de status. O script
`framework/host/ubuntu.kvm/Disable-TestAutomation.ps1` remove as duas regras se tiverem o
comentário do auxiliar. Ele mantém as regras manuais e as antigas sem esse comentário.

A cada inicialização, o lançador também tenta aplicar a regra sem solicitar a senha do
sudo. Se não conseguir confirmar que a porta está aberta, emite um aviso com o nome do
serviço de configuração. Entre as causas possíveis estão a ausência do ufw, a
impossibilidade de ler seu estado, a recusa da regra ou um erro do auxiliar.

<a id="42d38664-0022"></a>

<a id="per-cycle-diagnostic-capture"></a>

## Captura de diagnóstico por ciclo

`Save-GuestDiagnostic` (Test.Diagnostic.psm1) é executado no fim do ciclo para
trazer um snapshot do convidado para o hospedeiro. Usa uma cadeia de estratégias
com três níveis: **SSH com chave -> SSH com senha -> console**. SSH é o padrão
porque funciona da mesma forma em todo hospedeiro (Linux / macOS / Windows),
sem um injetor de teclado específico do hospedeiro, um serviço do hospedeiro
acessível pelo convidado ou um shell interativo em `tty1`. O nível de console
é a alternativa de emergência quando o próprio SSH é o problema (sshd inativo,
chave de hospedeiro divergente, falha de autenticação); quando SSH está saudável,
o diagnóstico é enviado imediatamente, sem a latência da digitação no console
e a corrupção de teclas (ausências na tabela de caracteres, tratamento de Shift
específico do hospedeiro).

Nenhum nível pode substituir as evidências deixadas por outro. Um nível que
falha após capturar saída mantém essa saída em seu próprio arquivo ao lado da
captura principal, `<stamp>.system.diagnostic.<Id>.key-ssh.txt` ou
`.password-ssh.txt`, e o manifesto lista cada um desses arquivos em
`rungEvidence`, com seu código de saída e seus indicadores de tempo limite
e truncamento. O nível de console faz o convidado enviar para
`<stamp>.system.diagnostic.<Id>.console.txt`: um envio que chega a tempo é
renomeado para a captura principal, e um que chega depois que o nível desistiu
permanece com seu próprio nome. Quando todos os níveis falham, a captura
principal contém a saída malsucedida mais informativa -- `$lastResult`
mantém a mais completa das capturas SSH.

Cada nível SSH retém até 16,777,216 caracteres por fluxo. Um relatório maior
que o limite é informado como truncado e o nível como malsucedido, transferindo
a captura para o próximo nível; por isso, o limite fica muito acima de um
relatório real: um convidado que executa Kubernetes com um projeto implantado
já produz cerca de 600 KB.

A etapa de console baixa apenas `framework/automation/Get-SystemDiagnostic.ps1` para
`/tmp` no convidado. Por isso, o script não importa nenhum módulo. Ele define o próprio
nível de log, formata as mensagens e contém todos os textos em en-US. Em um checkout, usa
os catálogos compilados no idioma configurado.

Depois de alterar uma mensagem, compile os catálogos. Execute
`pwsh -NoProfile -File framework/tools/Update-SystemDiagnosticText.ps1`. O teste
`Test.SystemDiagnosticSelfContained.Tests.ps1` falha até que a cópia incorporada
corresponda ao catálogo.

Toda a captura é executada em `Invoke-GuestDiagnosticWorker.ps1`, supervisionada
por um **prazo monotônico de 300 segundos**. Isso inclui a inicialização do
processo, amostras do hospedeiro e do convidado, chamadas ao driver do hospedeiro,
consulta de credenciais, SSH, entrada no console e limpeza. Cada tentativa SSH
tem um **limite de 60 segundos**; drenagem de fluxos, encerramento da árvore de
processos e liberação de recursos compartilham esse limite. A limpeza bloqueante
é executada fora do runspace PowerShell do chamador.

O worker restaura o nome de usuário SSH e o endereço comprovado do convidado
atual, o driver do hospedeiro e a localidade resolvida do operador. Importa-os
em um processo separado para preservar o estado do driver do executor ativo.
SSH com senha passa `SSHPASS` somente no ambiente do cliente filho.

Checkpoints atômicos e específicos da invocação preservam as amostras concluídas
e a saída SSH parcial antes de iniciar outra alternativa. O supervisor grava
o `.manifest.json` final, incluindo `diagnosticOutcome`, `timedOut`,
`budgetExceeded`, `elapsedSeconds` e o status de limpeza do worker. Um worker
cujo prazo expirou produz `reasonCode: diagnostic-deadline-exceeded`; o idioma
de exibição não determina o resultado. A falha de diagnóstico continua sendo
não fatal para a sequência, e o watchdog do ciclo continua independente.

O wrapper Linux de fetch também ativa um gravador de diagnóstico no convidado
antes de iniciar uma invocação não sensível. Ele funciona independentemente do
pipeline do console e do SSH. A cada 30 segundos, registra UTC, ID de boot e
uptime, IDs da invocação, CPU/estado por thread e uma quantidade limitada de
pilhas de threads executáveis, que consomem muita CPU ou estão bloqueadas,
pressão, interrupções, estatísticas de disco, atributos dos canais VMBus e
mensagens recentes do kernel. Os inventários de processos usam nomes de
comandos sem argumentos nem ambiente. Pilhas ausentes ou sem permissão ficam
explícitas na amostra. Credenciais conhecidas do ambiente, atribuições de
segredos, cabeçalhos de autorização e blocos de chaves privadas são filtrados
antes da retenção local ou do envio; etapas sensíveis desativam o gravador e o
trace.

Cada coleta tem limite de 8 segundos e mais 1 segundo para encerramento. O
gravador mantém oito amostras de até 128 KiB cada, para após 240 amostras ou duas
horas e verifica o shell que o invocou a cada segundo durante a espera. Coletas e
envios em andamento mantêm seus próprios limites quando esse shell termina. O
campo `sampleDurationSeconds` e os limites de bytes tornam visível o custo da
coleta. Os valores manuais opcionais `EXEC_RECORDER_INTERVAL_SECONDS` (1-300) e
`EXEC_RECORDER_MAX_SAMPLES` (1-240) alteram o intervalo e a quantidade de
amostras; `EXEC_RECORDER=0` desativa a gravação. Esses controles não alteram o
prazo de execução da carga de trabalho. Em um hospedeiro Linux de validação local,
uma coleta levou 24 ms e produziu aproximadamente 19 KiB; meça separadamente o
convidado ARM64.

O runner fornece um caminho relativo `E_RECORDER_PATH` vinculado à integridade
e direcionado à pasta existente do convidado no ciclo. O wrapper reutiliza a
origem resolvida do hospedeiro ou as coordenadas confiáveis do seed; preparar a
captura não faz outra chamada ao driver do hospedeiro. Cada amostra substitui
`execution.system.diagnostic.<stepInvocationId>.txt` pelo handler de upload
existente `/diagnostics/<cycle>/<guest>/<file>`, cuja gravação atômica e limite
de 5 MiB também se aplicam aqui. Cada POST tem limite de 6 segundos, além do
prazo de encerramento; falhas no envio aparecem na próxima amostra e no arquivo
local `status`. O envio final marca o gravador como parado. As amostras locais
permanecem no diretório privado `/tmp/yuruna-fae-recorder.*` indicado no log de
execução até que uma invocação posterior nesse convidado remova o diretório e o
perfil indicados no log anterior, depois que a invocação dona deles tiver
terminado, ou até a limpeza do convidado. Uma invocação iniciada pelo payload de
uma invocação em execução mantém o diretório e o perfil dessa invocação externa
e os indica em linhas `# retained:` do próprio log. Sem um endpoint de status, a
gravação local continua funcionando.

Após uma invocação lenta ou com falha, `fetch-and-execute.<id>.evidence.json` e o
registro de evidências de execução de `step_end` distinguem timeout do SSH,
trace ausente, divergência de invocação, saída parcial e captura completa. Um
envio anterior do gravador continua vinculado quando o SSH não responde, com o
UTC e a idade do heartbeat. Assim, a duração de uma tentativa de captura não
oculta a ausência de um artefato.

**Verificação prévia de Wait-SshReady.** Sequências frequentemente terminam com
"Reboot the
VM", portanto o convidado pode estar reiniciando quando `Save-GuestDiagnostic`
é executado. Sem uma barreira que exija um handshake real, a chamada seria
interrompida em `Get-GuestAddress` (pasta por convidado vazia) ou gravaria um
arquivo quase inútil cujo conteúdo seria apenas o erro de conexão SSH (uma
condição de corrida "half-up sshd", com a porta 22 aberta, mas o sshd ainda
estabelecendo o vínculo).
`Wait-SshReady` consulta um handshake real `echo yuruna-ssh-ready` e resolve
novamente `Get-GuestAddress` a cada iteração, para que uma entrada KVP que se
estabelece tarde no comutador externo do Hyper-V seja reconhecida automaticamente.
Ao esgotar o tempo limite, os níveis SSH são ignorados, e a alternativa de
console pode usar o orçamento restante.

O orçamento de espera é limitado por `min(180, remaining-of-total-budget)`,
para que uma chamada próxima do prazo não leve o ciclo além do limite de
`$SaveGuestDiagnosticTotalTimeoutSeconds`. 180 s cobrem a sondagem ARP
(~5 s) + a inicialização típica do Linux após uma reinicialização (60-120 s) + margem.

<a id="42d38664-0023"></a>

<a id="watchdog-and-per-cycle-resilience"></a>

## Watchdog e resiliência por ciclo

O trabalho do executor externo é manter o interno em execução para sempre.
A detecção de heartbeat obsoleto, a proteção de instância única e o protocolo
de espera progressiva após pausa por falha ficam em
[Watchdog](../runner-outer-loop.md#watchdog-and-heartbeat-protocol). A visibilidade
do fluxo de logs por etapa é controlada por [Níveis de log](../loglevels.md).

**`config/template/test.config.yml.template`.**

Reparo automático do hospedeiro: 0, o padrão, mantém o recurso desativado;
a ativação recomendada usa 2, e 1 é tratado como 2 porque um único tempo limite
não comprova o problema. Contam apenas ciclos concluídos cuja varredura de
restauração das VMs de serviço encontrou o canal de controle do hipervisor sem
resposta e nenhum serviço respondendo. Recusa de acesso, utmctl ausente, falta
de sessão gráfica, saída desconhecida, outras fases (git, rede, cofre ou
pacotes) e ciclos abortados, pausados ou em drenagem nunca contam. Uma resposta
do hipervisor zera a contagem. Há no máximo uma tentativa automática por dia
UTC; ela nunca ocorre com o pool pausado ou em drenagem e nunca força a parada
do UTM ou de seus auxiliares. A ação só é executada em plataformas que passaram
pela qualificação nativa. Nas demais, o executor registra a evidência e o motivo
para não agir, e Test-RunnerConfig emite um aviso. A configuração cycle do pool
prevalece, inclusive quando define 0.

O watchdog externo não é um segundo orçamento de etapa: runner.stepHeartbeat é
atualizado no início de cada etapa, e o executor externo encerra todo o processo
interno quando uma etapa permanece sem atualização por mais que esse limite.
Por isso, ele precisa exceder o maior orçamento de etapa pedido por qualquer
sequência. Um limite menor encerraria uma etapa apenas lenta como se o executor
estivesse travado, substituindo uma falha que identifica a etapa por outra que
não identifica nada.

O limite de 3600 segundos do modelo deixa uma margem para a carga de trabalho do
Visual Studio Code. Essa etapa pede 3000 segundos e levou 2828 segundos em um hospedeiro
Hyper-V ARM64, no qual o convidado Linux executa esse trabalho a cerca de um
terço da velocidade observada em outros ambientes (docs/host-hyperv.md).
Essa execução foi concluída com sucesso; um watchdog de 2700 segundos a teria
encerrado cerca de cem segundos antes do fim. Hospedeiros que concluem a etapa
em minutos não pagam pelo tempo adicional. O custo de um limite generoso é o
tempo para detectar uma etapa realmente travada, e preambleTimeoutSeconds
continua limitando a fase em que uma parada nunca é legítima.

<a id="fault-points-for-chaos-tests"></a>

<a id="42d38664-0025"></a>

### Pontos de falha para testes de caos

`Test.FaultInjection.psm1` nomeia os pontos em que um teste pode disparar uma
falha dentro do laço composto: `cycle-import` (o processo por ciclo, com os
módulos carregados), `inner-import` e `before-inner-pid` (o processo interno),
`step-heartbeat`, `capture` (antes de cada captura de tela de `Wait-ForText`),
`ocr`, `ledger-read` e `status-write`. Um ponto só dispara quando
`YURUNA_FAULT_POINTS` o nomeia (`name[:throw|exit|hang|kill]`, separados por
vírgula) E a pasta de runtime contém o marcador exclusivo de testes
`fault-injection.enabled`, que o runtime do próprio executor nunca tem; cada
ponto disparado primeiro acrescenta uma linha a `fault-injection.log`. Todo
ponto de chamada testa a variável antes de qualquer outra coisa, portanto um
ciclo sem ela paga uma única leitura do ambiente. Os casos de caos em
`Test.RunnerThreeProcess.Tests.ps1` disparam pontos dentro dos processos reais
residente, de ciclo e interno e verificam o estado final: uma não aprovação
contabilizada e um residente ainda em execução.

<a id="42d38664-0024"></a>

<a id="exit-codes"></a>

## Códigos de saída

| Código | Significado |
|------|---------|
| `0` | Sucesso, incluindo um ciclo aprovado ou uma parada ordenada do executor residente |
| `1` | Um ou mais convidados falharam, ou houve um erro comum na verificação prévia |
| `2` | Uma verificação não pôde emitir um veredito, ou um despacho de execução única não executou um ciclo |
| `70` | Um ciclo terminou normalmente sem um registro de resultado utilizável |
| `75` | Nenhum convidado falhou, mas um convidado planejado foi omitido (ciclo degradado) |
| `78` | A verificação de configuração recusou o ciclo antes da execução dos testes |

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Voltar para [Yuruna](../../README.md)
