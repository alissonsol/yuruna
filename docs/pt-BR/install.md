<a id="429fb30b-0001"></a>

<a id="scripts-de-instalação-do-yuruna----fundamentação"></a>

# Fundamentos do instalador

Este arquivo reúne a fundamentação essencial dos três instaladores de
bootstrap:

- [install/Install-YurunaHyperVHost.ps1](../../install/Install-YurunaHyperVHost.ps1)
- [install/macos.utm.sh](../../install/macos.utm.sh)
- [install/ubuntu.kvm.sh](../../install/ubuntu.kvm.sh)

Os scripts permanecem deliberadamente pequenos -- cada seção aqui
corresponde a um divisor `# --- REGION: Section name` no corpo do script.
Um comentário comum `# See https://yuruna.link/429fb30b` perto
do topo de cada instalador é o ponto de entrada do operador para este
documento; a partir dali, navegue até a seção correspondente ao divisor
acima do código em estudo.

As âncoras permanentes usam a chave do documento mais um sufixo hexadecimal
de quatro dígitos, como `https://yuruna.link/42xxxxxx-yyyy`. Elas permanecem
estáveis quando um título é reformulado.

A mesma convenção `# --- REGION: https://yuruna.link/42xxxxxx-yyyy` é
usada por [memory.md](../memory.md), [definition.md](../definition.md),
[vmconfig.md](../vmconfig.md) e [network.md](../network.md).

---

<a id="429fb30b-0002"></a>

## Todos os hospedeiros (fundamentação compartilhada)

Os instaladores levam as ferramentas que gerenciam à release mais recente que a
fonte de cada uma oferece, comparam-nas com os mínimos em
`automation/Yuruna.Requirement.yml` e relatam versões abaixo dos mínimos sem
transformar uma instalação concluída em falha. Um mínimo é a versão mais antiga
que o framework aceita, não uma versão em que ficar. No Ubuntu, uma execução
assistida sem `--all-users` deixa onde está um pacote que já atende ao seu
mínimo e lista a release mais nova em vez de instalá-la, de modo que uma
execução em um hospedeiro preparado não precisa de `sudo`; o `--all-users` e
a atualização do hospedeiro levam cada ferramenta à mais nova como antes. Cada
instalador termina
com um relatório "Newer versions available": cada ferramenta gerenciada cuja
fonte ainda oferece uma versão mais nova, com o motivo pelo qual a execução não
a atualizou, e `unknown` para uma consulta que não respondeu. As verificações
de mínimo omitem ferramentas que o instalador não pode atualizar. No Windows,
isso inclui o curl integrado, gerenciado pelo Windows Update; uma execução sob
o pwsh entrega a atualização do PowerShell a um processo do Windows PowerShell
que a executa depois que o instalador termina e verifica a versão em uso.
A plataforma AMD no Ubuntu preserva o Python do
sistema, vinculado à ABI. O macOS corrige a
precedência no PATH e as cópias do Homebrew em duas passagens antes de relatar
pendências. Veja a [política do Ubuntu](https://yuruna.link/429fb30b-0035) e a
[correção no macOS](https://yuruna.link/429fb30b-0029).

<a id="429fb30b-0003"></a>

### Log de instalação

Cada instalador espelha stdout+stderr em um arquivo de log e no
terminal, para que uma falha no meio da instalação possa ser inspecionada
depois. Os instaladores de shell usam um FIFO e um `tee` em segundo plano
(em vez de `exec > >(tee ...)`) para que o caminho de EXIT possa esperar o
tee esvaziar o buffer, mantendo o arquivo completo mesmo em uma saída
abrupta -- um tee por substituição de processo fica órfão e pode ser morto
antes de esvaziar sua escrita com buffer de bloco. O log é gravado por padrão em `~/.yuruna/logs`. Defina
`YURUNA_INSTALL_LOG` para escolher outro caminho.

No Windows o modo de falha é diferente: a reexecução elevada roda em uma
janela de console SEPARADA que desaparece no instante em que o script
termina ou morre, sem deixar nada na tela para ler. Por padrão, o instalador registra
cada etapa elevada no log de instalação em `~/.yuruna/logs`. O caminho é gerado uma vez
e repassado por todas as reexecuções via `-LogPath`, de modo que a linha
impressa antes da reexecução com UAC nomeia exatamente o arquivo que a
janela elevada escreve, e cada etapa acrescenta a esse mesmo arquivo.

<a id="429fb30b-0004"></a>

### Categorias de resultado e o armazenamento de fatos

O `install/Invoke-YurunaSetup.ps1` classifica cada etapa em uma de cinco categorias, e
o relatório final imprime todas as cinco:

- **Done** -- a etapa fez seu trabalho e nada ficou pendente.
- **Skipped** -- o operador recusou a etapa. Esta categoria é a que mais
  importa: uma instalação que silenciosamente deixa de fazer algo é lida
  como uma instalação que já fez aquilo.
- **Blocked** -- a etapa não pôde ser executada porque algo de que ela
  precisa falhou. Mantida separada de Skipped para que uma cascata nunca
  seja lida como uma decisão -- uma etapa bloqueada por uma falha anterior
  é um fato diferente sobre a máquina do que uma etapa que o operador
  recusou.
- **Warned** -- o meio-termo para o qual as outras quatro não têm espaço:
  a etapa fez seu trabalho e algo que ela não pode corrigir sozinha
  continua pendente (uma concessão de TCC exige encerrar o terminal; um
  Mac sem tampa nunca expõe todas as proteções do pmset). Sem ela, as
  únicas codificações honestas restantes são um PASS que esconde a
  condição e um FAIL sem caminho para o verde.
- **Failed** -- a etapa foi tentada e não funcionou.

Ao lado das categorias, um armazenamento de fatos registra o que as
etapas posteriores têm permissão de assumir. Cada fato tem TRÊS valores
de propósito: `ok`, mais as duas maneiras pelas quais um fato pode estar
ausente -- `declined` (ninguém pediu por ele) e `failed` (tentado, não
funcionou). Um booleano colapsa esses dois, e o colapso imprime "a
prerequisite failed" para uma execução em que o operador escolheu não ter
a coisa.

<a id="429fb30b-0005"></a>

### Divisão em dois repositórios

O instalador é distribuído em DOIS repositórios que compartilham o mesmo
script:

- público `https://github.com/alissonsol/yuruna`       (o clone funciona sem autenticação)
- privado `https://github.com/alissonsol/yurunadev`    (o clone exige autenticação no GitHub)

A cópia de cada repositório aponta o padrão de `$YurunaRepo` /
`$YURUNA_REPO` para sua PRÓPRIA URL, de modo que o comando de uma linha
`irm | iex` (ou `curl | bash`) clona o repositório de onde o operador
baixou o script. Ambas as constantes permanecem definidas
independentemente de qual cópia é executada, para que a lógica de checkout
existente abaixo possa reconhecer o remoto do qual uma execução anterior
clonou -- e pular um pull que ficaria travado esperando por credenciais do
GitHub que esta execução não tem.

<a id="429fb30b-0006"></a>

### Fixação de release + integridade assinada

`VERSION` (CalVer, `YYYY.MM.DD` ou `YYYY.MM.DD.N` para um patch) é a fonte da verdade para as releases.
No momento da release, o `tools/Update-YurunaReleaseManifest.ps1` regenera
`install/install.sha256`, o assina (`install/install.sha256.sig`, RSA-4096),
executa o gate ASCII/sem-BOM como pré-condição obrigatória e atualiza a única
tag ainda fixada em uma URL -- o caminho de download verificado do README --
de modo que o trabalho por release seja apenas: atualizar `VERSION`, rodar o
script, criar a tag. Os instaladores não carregam versão embutida; eles leem
`VERSION` no momento da instalação.

O PADRÃO do clone permanece no branch móvel `main`, então uma instalação
normal **atualiza o framework automaticamente a cada ciclo**. O executor busca
o branch upstream configurado e instala sua revisão exata, inclusive quando
o remoto retorna a uma revisão anterior ou substitui seu histórico. Ele
preserva a revisão anterior em uma referência local de backup e mantém os
arquivos não rastreados de configuração do operador e os dados de execução.
Arquivos rastreados com alterações locais ou arquivos recebidos que
sobrescreveriam dados locais bloqueiam a atualização com uma falha na
verificação prévia que orienta a correção. O atualizador nunca faz merge ou
rebase das alterações do cliente no código baixado do framework. Para
congelar um hospedeiro na release atual, passe `-PinVersion` (Windows) /
`PIN_VERSION=1` ou `--pin-version` (macOS, Ubuntu): após clonar, o
instalador lê o arquivo `VERSION` do repositório e faz o checkout dessa tag
como HEAD destacado, que o pull por ciclo deixa intocado.
Um `-YurunaBranch <tag>` / `YURUNA_BRANCH=<tag>` explícito fixa em
qualquer release específica.

O projeto é atualizado de forma independente: um novo clone de
`repositories.projectUrl` é validado antes de substituir o checkout anterior
do projeto. Esse processo também aceita a substituição do histórico do Git
e origens `file:///`. `-NoGitPull` desativa as atualizações do framework;
`-NoProjectClone` desativa a substituição do projeto de forma independente.

Os comandos de uma linha por conveniência permanecem em `refs/heads/main`
(mais recente, NÃO VERIFICADO). O caminho de instalação **verificado** --
baixar o instalador + `install.sha256` + `.sig` + a chave pública
empacotada, verificar a assinatura (`openssl` no macOS/Linux, .NET no
Windows PowerShell), depois o hash, depois executar -- está documentado em
[install/README.md](../../install/README.md); a impressão digital da chave de
assinatura está em [install/keys/README.md](../../install/keys/README.md).

<a id="429fb30b-0007"></a>

### Tolerância a uma referência de tag com prefixo v

As tags canônicas de release do Yuruna são **CalVer puro** (`YYYY.MM.DD`,
sem `v`), e a ferramenta de release (`tools/Update-YurunaReleaseManifest.ps1`)
valida `VERSION` como CalVer puro e se recusa a criar uma variante com `v`.
Um humano, uma ferramenta ou um argumento `-YurunaBranch` /
`YURUNA_BRANCH=` ainda pode pedir a forma errada, e uma referência com
prefixo `v` não resolve quando existe apenas a tag CalVer pura.

Por isso, cada instalador passa a referência solicitada por um resolvedor
(`Resolve-YurunaRef` / `resolve_yuruna_ref`) antes de clonar ou fazer
checkout:

- Uma referência que não tem formato CalVer (`main`, um nome de branch)
  passa inalterada -- não há variante a tentar.
- Uma referência em formato CalVer que resolve no remoto é preferida como
  foi digitada.
- Uma referência em formato CalVer que NÃO resolve, mas cuja variante com
  `v` alternado resolve, é trocada pela variante com um aviso, de modo que
  a divergência se autocorrige em vez de fazer o clone falhar.
- Quando nenhuma das formas resolve, o instalador avisa que a tag da
  release fixada provavelmente ainda não foi publicada (`VERSION` e a
  fixação do instalador ficaram à frente da tag) e retorna a referência
  inalterada, para que a falha nomeie a causa real. A saída de emergência
  do operador é `-YurunaBranch main` / `YURUNA_BRANCH=main`.

Nos instaladores de shell, o resolvedor retorna a referência na **stdout**,
então todo aviso é escrito na stderr -- caso contrário o texto do aviso
seria capturado em `YURUNA_BRANCH` junto com a referência.

<a id="429fb30b-0008"></a>

### O repositório de desenvolvimento acompanha o main mais recente

O repositório privado de desenvolvimento (`yurunadev`) só recebe tag na
release semanal, então no meio da semana seu padrão de CalVer fixado não
resolve para nada. Quando o basename do remoto de destino é `yurunadev` e o
operador **não** fixou uma referência explicitamente, o instalador
acompanha `main` (código mais recente) em vez da tag de release. Por isso
cada instalador registra logo no início se a referência foi fornecida
explicitamente (`$script:YurunaBranchExplicit` / `YURUNA_BRANCH_EXPLICIT`),
em vez de comparar com o valor padrão depois; um pedido explícito
sempre vence esse fallback.

<a id="429fb30b-0009"></a>

### Preflight de requisitos de sistema

Linhas de base testadas:

- Hospedeiro Windows: 32 GB de RAM, 512 GB livres no drive do sistema, Windows 11
  Pro/Enterprise/Education ou Windows Server com Hyper-V em AMD64 ou
  ARM64, 16+ núcleos físicos.
- Hospedeiro macOS: 32 GB de RAM, 512 GB livres, macOS 26+ em arm64, 16+ núcleos.
- Hospedeiro Ubuntu: 32 GB de RAM, 512 GB livres, Ubuntu 26+ em amd64, 16+ núcleos.

Qualquer coisa abaixo disso é permitida, mas NÃO TESTADA -- o script
pergunta ao operador antes de prosseguir, para que um hospedeiro abaixo das
especificações não queime uma hora de instalações só para falhar no
primeiro ciclo. A contagem de núcleos físicos é a exceção no
Windows: ela é reportada como recomendação e nunca pergunta nada, porque um
hospedeiro abaixo de 16 executa o harness corretamente, apenas mais devagar, e
nenhuma máquina Windows ARM64 chega a 16. Fora isso, a verificação é
silenciosa quando todos os requisitos são atendidos. No Windows ela é
controlada por `-SkipPreflight` para que as reexecuções internas (elevação
por UAC, bootstrap PS5->PS7) não perguntem de novo.

<a id="429fb30b-000a"></a>

### Pare os processos do Yuruna em execução antes de atualizar

As reexecuções do instalador precisam poder atualizar no lugar os pacotes
instalados e o repositório. Uma execução de testes ou um serviço do Yuruna
ainda ativo pode manter arquivos abertos na árvore de trabalho ou ocupar uma
porta de serviço. O instalador força a parada do executor externo, do `pwsh`
interno de cada ciclo, do servidor HTTP de status desacoplado com seu beacon
de endereço do hospedeiro, do serviço Syzygy e do serviço de configuração. Ele
aguarda o encerramento desses processos antes que a atualização do repositório
renomeie o checkout. A renomeação falha enquanto algum deles ainda mantiver
um handle dentro da árvore.

Os alvos são coletados de três canais, unidos para que um serviço seja
capturado mesmo quando um dos canais o perde:

1. Os arquivos de PID que o próprio executor/servidor escrevem
   (`runner.pid`, `inner.pid`, `server.pid` sob o diretório de runtime).
   São autoritativos e legíveis mesmo quando a linha de comando do
   processo não é -- no Windows, um executor iniciado sob outra conta (por
   exemplo, um usuário dedicado "Yuruna Test") reporta um
   `Win32_Process.CommandLine` VAZIO para o instalador, então a varredura
   por linha de comando (canal 2) silenciosamente o ignora; o arquivo de
   PID não.
2. Correspondência de padrão na linha de comando -- captura um executor
   ad-hoc iniciado fora do diretório de runtime gerenciado, cuja
   localização do arquivo de PID não pode ser prevista. Os padrões são
   `Start-TestRunner.ps1`, `Invoke-InnerRunner.ps1`,
   `Debug-TestSequence.ps1`, `Start-HostService.ps1`, `.host-service.ps1`,
   `Start-SyzygyService.ps1`, `.syzygy-service.ps1`,
   `Start-HostAddressBeacon.ps1` e `Start-ConfigurationService.ps1`. Os scripts
   gerados `.host-service.ps1` e `.syzygy-service.ps1` têm padrões próprios
   para que o instalador encontre as instâncias desacopladas. O beacon e o
   serviço de configuração não escrevem arquivos de PID que o instalador leia.
3. Os processos à escuta na porta configurada do serviço do hospedeiro,
   na porta padrão `8080` do serviço do hospedeiro e na porta padrão `8081`
   do serviço Syzygy. A verificação também encontra serviços iniciados fora
   do executor.

A espera cobre apenas os PIDs efetivamente parados, não todos os
candidatos. Um candidato que já havia sumido, ou que a validação de
identidade (abaixo) rejeitou, nunca sai por conta do instalador. A porta
8080 é o caso comum: quando ela é mantida pelo `http.sys` em nome de um
listener hospedado por driver, o canal 3 reporta o processo System (pid 4)
como seu dono -- esperar por ele é uma parada garantida de 20 segundos
terminando em um aviso que nomeia um processo que ninguém pode nem deve
parar.

No Windows, todo alvo é encerrado junto com toda a sua árvore de filhos
via `taskkill /T /F`. `/F` é um TerminateProcess forçado -- NÃO o Ctrl+C
suave de console que um `taskkill` simples (ou um `^C` acidental) envia,
que apenas coloca o executor no desligamento gracioso "sair após o ciclo
atual". Esse caminho gracioso pode levar muitos minutos (um ciclo completo
de VM) para realmente sair, e prende o checkout todo esse tempo -- a exata
falha "a instalação prossegue enquanto o executor ainda está de pé" contra
a qual esta etapa protege.

<a id="429fb30b-000b"></a>

### Validação de identidade do PID antes de encerrar

Os PIDs candidatos são deduplicados, o próprio PID do instalador é
descartado, e cada sobrevivente tem sua identidade validada antes que algo
seja encerrado: apenas PIDs cujo executável é um interpretador PowerShell
(`pwsh` / `powershell`) são parados, porque todo alvo real -- o executor
externo, o executor interno de cada ciclo, o serviço do hospedeiro desacoplado
-- é um processo PowerShell.

Duas maneiras pelas quais um PID inocente chega à lista de candidatos:

- Um arquivo de PID deixado por uma execução que travou guarda um inteiro
  bruto que o kernel pode ter RECICLADO desde então para um processo não
  relacionado; encerrar essa correspondência (no Windows, `taskkill /T /F`
  em toda a sua árvore) derrubaria um processo inocente.
- Nos caminhos de inicialização `bash <(...)` / `-c "<script>"`, o próprio
  texto do script do instalador carrega os nomes de padrão `.ps1` em argv,
  então um padrão de `pgrep -f` pode corresponder a ESTE instalador ou ao
  seu subshell de keepalive do sudo. Encerrar essa correspondência poderia
  ceifar o `tee` do próprio log do instalador (SIGPIPE sem nenhum trap de
  PIPE instalado -- o instalador morre) ou seu keepalive do sudo.

Restringir pelo nome do executável fecha o segundo caso, e o primeiro
sempre que o PID reciclado pertence agora a algo que não seja PowerShell:
`pwsh` para todo alvo real; `bash` / `tee` / `sleep` / ... para tudo que
NÃO deve ser tocado. Os instaladores bash leem `ps -o comm=` -- o nome do executável,
NÃO o argv, que o caminho de inicialização contamina com os nomes dos
padrões -- usando `-ww` para que o `ps` do BSD/macOS não trunque a saída
quando nenhum TTY está anexado. Um `comm` vazio para um pid VIVO
significa que o `ps` não conseguiu reportá-lo; o pid é mantido em vez de
desabilitar silenciosamente a parada (uma degradação para o comportamento
anterior à validação). Isso espelha a verificação de identidade de PID do
lado PowerShell (a proteção de pid obsoleto do `Start-TestRunner.ps1`).

O nome do executável não distingue um executor de um processo PowerShell
não relacionado que herdou seu PID -- entre eles, o shell que iniciou o
instalador. Por isso, um PID lido de um arquivo de PID também precisa
ainda pertencer ao seu dono: o processo executa um dos scripts do canal 2,
ou foi iniciado, com diferença de até dois segundos, no instante que o
registro `.start` ao lado do arquivo de PID indica (`runner.start` do
executor externo, `inner.start` do executor interno, ambos em ISO-8601 UTC).
O `server.pid` não tem registro de início, então o serviço do hospedeiro é
reconhecido apenas pela linha de comando. O Windows lê a linha de comando de uma única
listagem de `Win32_Process`, que também atende o canal 2, e o instante de
início de `Get-Process`; os instaladores bash leem `ps -o args=` e
`ps -o lstart=`.

<a id="429fb30b-000c"></a>

### Preservar a VM yuruna-caching-proxy-service

A VM de cache (`yuruna-caching-proxy-service`) guarda dezenas
de GB de conteúdo `.deb` / `.iso` pré-buscado, acumulado ao longo dos
ciclos. O instalador nunca para VMs do Hyper-V (nenhum `Stop-YurunaVM` /
`Remove-YurunaVM` em qualquer instalador), então o cache sobrevive às
reexecuções por padrão.

A etapa de parada de processos acima também não alcança as VMs: no Windows
cada VM roda sob um processo worker `vmwp.exe` cujo pai é o serviço de
gerenciamento do Hyper-V (`vmms`), e não um filho do executor, então o
encerramento da árvore de processos do `taskkill /T` nunca a alcança. No
macOS e no Ubuntu, os domínios do UTM / libvirt também não são filhos do
executor, e esses instaladores não emitem nenhuma parada/destruição de
domínio (o encerramento do UTM no macOS é controlado separadamente pela
preservação do cache, abaixo).

No macOS a detecção usa dois sinais: uma sonda de conexão TCP ao IP do
cache registrado na porta 3128 (autoritativa, independente de Apple Events)
e uma análise de fallback do `utmctl status` que trata todo status incerto
como "preservar". A sonda é o sinal que sobrevive a uma inicialização não
gráfica (SSH, sem Apple Events). O `utmctl status` sozinho não basta: por
SSH ele responde `utmctl could not reach UTM`, e ler isso como "não está
rodando" encerra o UTM e deixa a varredura de bundles órfãos apagar o cache.

Se o cache estiver rodando OU se seu estado for incerto, o instalador do
macOS pula a atualização do cask do UTM, para que uma janela de UTM
encerrado não permita que a varredura de bundles órfãos apague o spool
Squid de vários GB.

<a id="429fb30b-000d"></a>

### Renomeação de diretório que continua sendo uma renomeação

O `Move-Item` degrada uma renomeação de diretório que falha em uma cópia
recursiva seguida de exclusão -- é assim que ele suporta movimentações
entre volumes. Apontado para um checkout que está aberto, ele copia parte
da árvore (`.git` incluído) para o nome de destino, apaga os originais que
copiou e então falha no primeiro arquivo que não consegue tocar: uma árvore
de trabalho destruída, reportada como "the item is in use". Por isso, toda
movimentação de diretório no instalador do Windows passa por
`Move-YurunaDirectory`, um wrapper fino sobre
`[System.IO.Directory]::Move`, que é uma renomeação e nada mais -- ou ele
tem sucesso, ou lança uma exceção com ambos os caminhos exatamente como
estavam. Todo destino é irmão de sua origem, então a restrição de mesmo
volume do `[System.IO.Directory]::Move` nunca se aplica.

<a id="429fb30b-000e"></a>

### Checkout não mantido aberto

O resgate de não-ff abaixo precisa renomear o checkout para o lado, e no
Windows um diretório não pode ser renomeado enquanto algum processo mantém
um handle dentro dele -- na maioria das vezes um shell parado dentro da
árvore (seu diretório de trabalho a prende), ou um editor ou uma janela do
Explorer com a pasta aberta. Essa falha só apareceria depois das
instalações via winget, da habilitação do Hyper-V e do backup de
`test/status` -- minutos de espera por um surpreendente aborto "item is in
use". O instalador do Windows sonda isso logo no início com a mesma
operação que o resgate usa -- uma renomeação para o irmão
`<dir>.locktest` -- e, se passar, renomeia de volta, sem perturbar nada.

Além de nunca copiar (a sonda renomeia através de `Move-YurunaDirectory`;
veja [Renomeação de diretório que continua sendo uma renomeação](#renomeação-de-diretório-que-continua-sendo-uma-renomeação)),
duas propriedades impedem que a sonda custe mais do que ela reporta.

**Ela tira o diretório de trabalho do PROCESSO de dentro da árvore, não
apenas a localização do PowerShell.** Um processo mantém um handle aberto
em seu próprio diretório atual, e esse handle prende todos os pais contra
renomeação. O `Set-Location` move apenas a localização do PowerShell; o
diretório de trabalho no nível do SO com o qual o processo foi iniciado
permanece onde está, e a reexecução elevada o herda. Como a maneira
documentada de rodar o instalador é de dentro do checkout
(`install\Install-YurunaHyperVHost.ps1`), mover apenas a localização do PowerShell
deixa o instalador como o único processo bloqueando sua própria
atualização -- uma falha autoinfligida em toda execução.
`[System.IO.Directory]::SetCurrentDirectory` no diretório pai do checkout
o libera.

**Uma sonda que falha avisa; ela não aborta.** Só o resgate por reclone
precisa da renomeação. Um checkout que outra coisa mantém aberto ainda se
atualiza normalmente via `git pull`, então a sonda reporta a condição e a
instalação continua; o caminho de resgate reporta a própria falha se algum
dia for alcançado.

Na entrada, a sonda também repara um `<dir>.locktest` que uma execução
interrompida deixou para trás, em qualquer uma das formas que ele pode
ter: o checkout inteiro sob o nome da sonda (renomeado para o lado, nunca
renomeado de volta) é renomeado de volta, e uma árvore dividida entre os
dois nomes é mesclada de volta sobre o checkout e a sonda é removida. Os
dois lados de uma divisão são disjuntos, exceto pelos arquivos cuja cópia
teve sucesso e cuja exclusão não teve, e esses são idênticos byte a byte.
Esse reparo roda ANTES do retorno antecipado "sem `.git`, nada a mover",
porque qualquer uma das formas pode deixar o próprio `.git` do lado da
sonda -- e um checkout sem `.git` é lido como nunca clonado, o que manda o
caminho de atualização para um `git clone` sobre um diretório não vazio.

<a id="429fb30b-000f"></a>

### Puxar do remoto do repositório local, não do padrão do script

Para um checkout existente, o instalador puxa de qualquer remoto do qual o
repositório local foi clonado -- não do padrão `$YurunaRepo` /
`$YURUNA_REPO` que esta cópia do instalador distribui. Uma execução
anterior pode ter clonado o OUTRO repositório (o checkout público `yuruna`
funciona para todos; o checkout privado `yurunadev` precisa de autenticação
no GitHub) e não podemos migrar silenciosamente a árvore local do operador
para um remoto diferente.

Se o remoto local for `yurunadev`, demonstre acesso antes do `git fetch`:
o `git ls-remote` falha rápido em 401/403, poupando o operador de um
prompt de credenciais travado ou de uma transcrição de erro que parece que
o harness de testes quebrou quando faltava apenas autenticação. O pull é
pulado (não o resto da instalação), para que um contribuidor em uma sessão
instável ou não autenticada ainda consiga continuar iterando com o último
código bom conhecido em disco. `GIT_TERMINAL_PROMPT=0` falha rápido diante
de credenciais ausentes em vez de bloquear o instalador em um prompt
interativo `Username:`.

<a id="429fb30b-0010"></a>

### Backup e reclone em um pull não-ff

Quando o `git pull --ff-only` não consegue avançar o repositório local
(alterações não commitadas, commits divergentes, HEAD destacado), o script
move o checkout existente para o lado como um `<dir>.backup.<stamp>` com
data e hora e reclona do zero, em vez de deixar um estado meio atualizado.
O bloco de resumo final exibe o caminho do backup em destaque para que o
operador possa salvar edições locais antes de apagá-lo. Assim que o novo
clone está no lugar, o instalador move para ele o estado de execução, os
arquivos ativos de configuração e do cofre e suas versões anteriores
(veja abaixo).

<a id="429fb30b-0011"></a>

### Renormalizar as quebras de linha sob .gitattributes

O `.gitattributes` (commitado na raiz do repositório) trava LF para todo
tipo de texto que um convidado Linux lê -- `*.sh`, `*.yml`, `user-data`,
`meta-data`, etc. Adicionar o `.gitattributes` NÃO reescreve os arquivos
que já estão na árvore de trabalho: sem esta etapa, um desenvolvedor que
clonou com `core.autocrlf=true` continua com o `fetch-and-execute.sh` em
disco como CRLF, o serviço do hospedeiro serve esses bytes fielmente ao
convidado, e o bash do convidado engasga com `$'\r': command not found` na
linha 2. O instalador força uma reconstrução única da árvore de trabalho a
partir do índice, para que cada arquivo pegue as regras de `eol=`.

`core.autocrlf=input` também é fixado no repositório LOCAL, para que
qualquer arquivo futuro adicionado sem uma regra correspondente no
`.gitattributes` ainda evite CRLF no commit. A configuração local vence a
global; a mudança não toca os outros repositórios do usuário.

O `.gitconfig.yuruna` (versionado na raiz do repositório) é incluído via
`include.path = ../.gitconfig.yuruna` para os padrões de `pull.rebase` +
`rebase.autoStash`, de modo que o `git pull` aqui faça rebase em vez de
criar commits de merge. O `include.path` pode ter múltiplos valores, então
a inclusão é adicionada de forma idempotente em vez de sobrescrever o que
mais o operador possa ter incluído.

Se a árvore de trabalho tiver alterações não commitadas, apenas o índice é
renormalizado (`git add --renormalize .`), para que o instalador não
atropele as edições locais. Caso contrário, o índice é esvaziado e o `git
reset --hard HEAD` reconstrói cada arquivo sob o `.gitattributes` atual.

<a id="429fb30b-0012"></a>

### Preservar o estado de runtime de test/status na atualização do clone

Reexecutar o instalador em um hospedeiro que vem executando ciclos não
pode perder o histórico do dashboard, as transcrições de log de cada ciclo
nem o estado do diretório de runtime (`status.json` com `history[]`,
`runner.gating.json`, `runner.quarantine.json`, `runner.pid`, flags de
controle). Nada disso é rastreado pelo git -- conforme o `.gitignore`, todo
subdiretório sob `test/status/` é ignorado como estado de runtime --, então
as etapas de fetch, checkout, pull e renormalização os deixam no lugar
(`git rm -r --cached . && git reset --hard HEAD` só toca os arquivos
rastreados), e uma atualização no lugar não copia nada.

Só um novo clone começa sem eles. Quando o `git pull --ff-only` não consegue
avançar, o instalador move o checkout para `<dir>.backup.<stamp>`, clona de
novo e move cada subdiretório de estado do checkout movido para o novo. O
backup fica ao lado do clone, então cada movimentação é uma renomeação no
mesmo disco: não precisa de espaço livre e termina na hora, por maior que
seja o histórico de ciclos. O git ignora os subdiretórios de estado, então o
novo clone não tem nenhum deles; um que exista mesmo assim é deixado como
está, em vez de receber o outro dentro dele. Um subdiretório que não for
movido é relatado como problema da instalação e continua no backup. Um
clone que não termina devolve o checkout movido ao lugar, com o estado
dentro.

Um novo clone leva os subdiretórios de execução sob `test/status/`,
incluindo o histórico de ciclos, os registros de desempenho, as capturas
e as chaves SSH geradas. Ele também preserva `host-data/` na raiz do checkout,
incluindo os discos do KVM e os dados SMB locais. Uma limpeza do Git que
remove arquivos ignorados também remove esses dados. O novo clone ainda leva
`config/current/`, `config/previous/`,
`vault/current/` e `vault/previous/`. Esses diretórios contêm as
configurações ativas, as credenciais do hospedeiro e suas versões
anteriores. Veja [arquivos de configuração e cofre](../../config/README.md).

<a id="429fb30b-0013"></a>

### A redefinição para a linha de base remove as VMs test-*

Uma instalação é uma operação de retorno à linha de base. Os processos do
serviço do hospedeiro + executor são encerrados antes (`stop_yuruna_processes` /
`Stop-YurunaProcess`); suas VMs não. O `test/Remove-TestVM.ps1`
enumera as VMs que correspondem ao prefixo `test-` e para + remove cada uma.
A VM `yuruna-caching-proxy-service` NÃO corresponde a esse prefixo e é
preservada. Uma falha aqui não é fatal -- um auxiliar de hipervisor travado
ou um arquivo de imagem bloqueado em uma VM não pode bloquear o resto da
instalação. A etapa roda DEPOIS da atualização do repositório, para que
usemos a versão recém-puxada do script e de seus módulos de driver de hospedeiro.

No Ubuntu, a ativação de grupo exige cuidado: `usermod -aG libvirt $USER`
adiciona o usuário a `/etc/group`, mas o conjunto de grupos efetivo do
shell ATUAL foi amostrado no login e não incluirá `libvirt` até um novo
login ou um `newgrp`, então o `virsh` falha com "Permission denied" em
`/var/run/libvirt/libvirt-sock` logo na primeira vez após a adição ao
grupo. Por isso a limpeza roda sob `sg libvirt` -- veja
[sg libvirt para a limpeza da primeira execução](#sg-libvirt-para-a-limpeza-da-primeira-execução).

<a id="429fb30b-0014"></a>

### Varredura de artefatos de root — o que uma execução com sudo deixa para trás

Os pontos de entrada se recusam a rodar como root, mas recusar só impede a
PRÓXIMA execução como root -- isso não faz nada quanto à máquina que uma
execução ANTERIOR já alterou, e esse estado é silencioso, duradouro e
parece bug de outra pessoa. Por isso o `install/Invoke-YurunaSetup.ps1` faz uma
varredura atrás dele através de
[`test/modules/Test.RootArtifact.psm1`](../../test/modules/Test.RootArtifact.psm1).

| Artefato | Como ele engana |
|---|---|
| Arquivos sob `test/status` pertencentes ao root | Os diretórios continuam graváveis pelo operador, então criar um arquivo NOVO ainda funciona e só a sobrescrita de um existente falha -- aparecendo como um erro de permissão vindo do código que por acaso o tocou primeiro, nomeando um arquivo json de runtime em vez da execução com sudo que o criou. |
| Um serviço do hospedeiro ou de configuração ainda escutando como root | Seu socket é invisível para um `lsof` sem privilégios, então a porta é lida como "livre mas impossível de reservar" e toda subida posterior recusa em uma porta que nada parece segurar. |
| Imagens base e bundles de VM sob o home do root | O hipervisor roda como o operador e não consegue alcançá-los, então são puro desperdício -- dezenas de GB dele. |
| Montagens SMB dos compartilhamentos de grupo/stash sob o home do root | No macOS, uma segunda montagem de um compartilhamento que o kernel já mantém é recusada com "File exists", o que o caminho de montagem reporta como falha de credenciais. |

A detecção nunca pergunta e nunca eleva: tudo é ou legível sem privilégios
ou sondado com `sudo -n`, que falha em vez de perguntar. Apenas o
`Clear-YurunaRootArtifact` eleva, e apenas por classe, após consentimento.

Exclusivo de Unix por construção. O setup do Windows roda elevado de
propósito, e uma execução elevada no Windows escreve arquivos que a conta
do operador ainda pode modificar, então não existe armadilha equivalente a
varrer.

<a id="429fb30b-0015"></a>

### Configurações de automação do hospedeiro após a instalação

Windows e Ubuntu apresentam `Enable-TestAutomation.ps1` como uma próxima etapa
explícita. Seus instaladores deixam alterações de suspensão da tela, bloqueio
e outras políticas do hospedeiro para o operador. O instalador do macOS aplica
as configurações após atualizar pacotes e o UTM, pois reinstalar ou atualizar
o UTM pode restaurar padrões que impedem a execução sem supervisão. Ele usa
`-SkipPoolStorage`: o questionário interativo de armazenamento continua sendo
uma decisão separada.

O código de saída 2 indica que as configurações possíveis foram aplicadas,
mas uma concessão TCC, senha de conta ou outra ação do operador ainda é
necessária. O instalador do macOS registra essa condição como pendência.
Feche e reabra o UTM para aplicar as configurações de App Nap e fechamento da
última janela. As permissões de privacidade do macOS continuam manuais.

<a id="429fb30b-0016"></a>

### Instalação do powershell-yaml

O `powershell-yaml` é exigido pelo `Resolve-CyclePlan` e por todo leitor de
YAML no harness. O pwsh 7 NÃO o distribui, e o preflight do
`test/Invoke-ProjectCycle.ps1` falha rápido com "powershell-yaml is not
installed" se o módulo estiver ausente -- o atrito de todo bootstrap em
hospedeiro novo. Cada instalador instala o `powershell-yaml` em uma versão
fixada (escopo CurrentUser): baixa o pacote dessa versão da PowerShell Gallery
e o recusa se o SHA-512 não corresponder ao hash publicado pela galeria.
Todos os instaladores e `Test.HostGit.psm1` mantêm a mesma versão e o mesmo
hash, e `Test.HostGitInstall` verifica a igualdade entre as cópias.
Para atualizar uma versão fixada, leia o SHA-512 em base64 de `PackageHash` em
`https://www.powershellgallery.com/api/v2/Packages(Id='<name>',Version='<version>')`
e compare-o com o `.nupkg` baixado antes de atualizar a versão e o hash em
todas as cópias. Isso impede que um pacote alterado substitua silenciosamente
o código importado pelos runners.
O `Install-PowerShellYamlIfMissing` (definido em
[test/modules/Test.HostGit.psm1](../../test/modules/Test.HostGit.psm1)
e reexportado via `Test.HostContract`) ainda é chamado a partir do
`Enable-TestAutomation.ps1` como rede de segurança para bootstraps com
clone manual.

<a id="429fb30b-003b"></a>

### Instalação do Pester

Os instaladores de hospedeiro executam [`tools/Install-TestModule.ps1`](../../tools/Install-TestModule.ps1),
que instala o Pester **6.x** mais recente no escopo CurrentUser. O executor das
suítes carrega essa linha (veja
[Executar as suítes](../test-harness.md#running-the-suites)), e o passo de testes do
pre-commit a exige no hospedeiro.

O instalador não remove nada. Um Pester mais antigo deixado no hospedeiro nunca é
selecionado: `tools/Invoke-TestSuite.ps1` e `tools/Invoke-SingleTestSuite.ps1` importam
o 6.x mais recente pelo caminho resolvido. Um `Invoke-Pester` sem qualificação carrega a
cópia instalada mais recente, seja qual for a linha, então execute as suítes pelo executor.

O instalador adiciona a versão fixada do PSScriptAnalyzer quando o módulo está
ausente ou é mais antigo que essa versão. Ele verifica o SHA-512 publicado pela
galeria e mantém as cópias instaladas. Uma falha aparece no resumo final do
instalador.

Um commit que prepara um arquivo de teste é recusado em um hospedeiro que tem `pwsh` mas
não tem Pester 6.x. Para instalar manualmente a versão mais recente da linha 6.x,
execute

```
Install-Module Pester -MinimumVersion 6.0.0 -MaximumVersion 6.999.999 -Scope CurrentUser -SkipPublisherCheck
```

---

<a id="429fb30b-0017"></a>

## Windows Hyper-V

<a id="429fb30b-0018"></a>

### Restrição de apenas ASCII

O `install/Install-YurunaHyperVHost.ps1` é invocado a partir de um Windows recém
instalado, onde o `pwsh.exe` ainda não existe, via `irm <url> | iex` a
partir do único shell que vem na caixa: o Windows PowerShell 5.1. O
`Invoke-RestMethod` do PS 5.1 NÃO remove um BOM UTF-8 inicial. Quando a
string da resposta é enviada por pipe para o `iex`, o caractere BOM
(`U+FEFF`) se torna o primeiro token de análise e o parser do PS 5.1 deixa
de reconhecer `param()` como construção de topo de script, falhando na
linha `[CmdletBinding()]` com `Unexpected attribute 'CmdletBinding'`.

A invocação direta como arquivo funciona de qualquer jeito -- tanto o
PS 5.1 quanto o pwsh lidam com arquivos prefixados por BOM em disco -- mas
o caminho `irm | iex` é o ponto de entrada documentado do instalador e ele
PRECISA funcionar. Por isso todo comentário, string, here-doc e
identificador no arquivo do instalador PRECISA permanecer em ASCII simples
de 7 bits. Sem travessões, sem aspas tipográficas, sem caracteres de
desenho de caixa. Se uma edição futura introduzir conteúdo não ASCII,
substitua-o por um equivalente ASCII (por exemplo, `--` em vez de um
travessão) em vez de adicionar um BOM.

Também registrado em
[memory.md](../memory.md#why-the-bootstrap-installer-must-stay-ascii-only).

<a id="429fb30b-0019"></a>

### Padrão de param() + compatibilidade com irm | iex

O bloco `[CmdletBinding()]` + `param()` está na linha 29 (depois dos
cabeçalhos `<#PSScriptInfo #>` e `<# .SYNOPSIS #>`). O `iex` do PS 5.1
aceita `param()` como construção de topo de script SOMENTE quando a entrada
não tem BOM inicial e `param()` está posicionado depois dos blocos de ajuda
baseada em comentários. Ambas as condições são restrições sobre o layout de
bytes do arquivo, não sobre a sintaxe do PowerShell.

<a id="429fb30b-001a"></a>

### Materialização com uma única busca

Sob `irm | iex` não existe `$PSCommandPath`, então as reexecuções de
elevação e de PS7 fariam cada uma um NOVO download do instalador a partir
da referência móvel -- passadas extras não verificadas, duas delas no
contexto elevado. Em vez disso, o instalador busca a fonte UMA vez para um
arquivo temporário sem BOM e reexecuta via `-File`, de modo que todo filho
roda a partir daquele único arquivo com um `$PSCommandPath` real e nunca
baixa de novo. O arquivo temporário é escrito fielmente byte a byte a
partir da resposta do IRM (não do `ScriptBlock.ToString()`, cuja fidelidade
de ida e volta no PS 5.1 não é verificada), de modo que os bytes
materializados correspondam ao instalador canônico. A busca sempre leva um
cache-buster (`YurunaCacheContent` quando definido, caso contrário um
carimbo de data/hora e um sufixo aleatório), de modo que uma cópia de CDN
mais antiga que a que o console está executando nunca é a materializada.

Antes de materializar, o instalador varre os temporários de materialização
obsoletos deixados por uma execução anterior que travou -- apenas
temporários com mais de uma hora, para que a proteção por idade nunca toque
o temporário recente de uma execução concorrente.

<a id="429fb30b-001b"></a>

### Autoelevação e bootstrap de PS5 -> PS7

Todo script do Yuruna que precisa de elevação diz isso logo no início, em
vez de surpreender o usuário no meio do caminho. Depois da verificação
prévia `Test-SystemRequirement`, o script se autoeleva via
`Start-Process -Verb RunAs` se ainda não estiver rodando como
Administrador. A reexecução preserva o shell do qual o usuário partiu --
`powershell.exe` no PS 5.1, `pwsh.exe` no PS 7+ -- para que uma sessão
pwsh não seja silenciosamente rebaixada para o Windows PowerShell ao
cruzar a fronteira do UAC.

Para o caminho de entrada `irm | iex`, o script baixado inicialmente não tem
`$PSCommandPath`, e o próprio `iex` não repassa argumentos ao código
invocado. A etapa de materialização estabelece um caminho de arquivo antes
da elevação. Esse arquivo fica em uma pasta que a conta não elevada pode
gravar, então o shell elevado nunca o executa diretamente: um processo no
mesmo nível não elevado poderia substituí-lo entre o prompt do UAC e a
leitura elevada. O instalador calcula o hash do próprio arquivo (SHA-256)
assim que inicia, e o shell elevado parte de um `-EncodedCommand` que cria
uma pasta nova em `%ProgramData%\yuruna` gravável apenas por Administrators
e SYSTEM, copia o instalador para lá, recusa-se a continuar quando o hash da
cópia difere e executa a cópia com os parâmetros explicitamente vinculados e
`-SkipPreflight`, para que o filho elevado não baixe o script de novo nem
solicite a verificação de requisitos outra vez. A pasta é removida quando a
execução termina.

Se o shell elevado ainda for PS 5.x, o bloco de bootstrap do PS7 instala o
`Microsoft.PowerShell` via winget, atualiza o PATH para que o `pwsh.exe`
resolva nesta mesma sessão, e reexecuta o script sob o pwsh. O filho herda
o token elevado, então não há um segundo prompt de UAC. O bloco de
bootstrap do PS7 precisa permanecer compatível com PS 5.1 (sem `?.` / `??`
/ ternário / operadores de encadeamento) -- o arquivo inteiro é analisado
de antemão, e mesmo um único token exclusivo do PS 7 impediria o arquivo
de carregar no 5.1 antes que esta verificação pudesse rodar.

Um `pwsh` ativo pode impedir a ativação do pacote ou ser encerrado durante a
substituição. Quando o WinGet oferece um `Microsoft.PowerShell` mais recente,
um processo oculto do Windows PowerShell espera até duas horas o instalador
terminar, executa `winget upgrade --id Microsoft.PowerShell` e verifica a
versão que o `pwsh` executa. O script fica em uma pasta nova sob
`%ProgramData%\yuruna` em que só Administradores e SYSTEM podem gravar. Ele
grava a linha final `RESULT:` em `<installation log>.pwsh-upgrade.log`, que
a execução seguinte lê. A janela para os próximos passos abre depois da
tentativa de atualização.

O WinGet fornece o PowerShell 7.7 e posteriores como MSIX. Se o
provisionamento falhar ou uma cópia mais antiga continuar à frente no PATH,
o instalador relata o problema e indica os passos de recuperação do MSIX para
a máquina. No ADK do Windows, o WinGet usa um único ID de pacote para
diferentes linhas de manutenção. O instalador seleciona a correção mais
recente da linha 26100 para uso geral e mantém instalações da linha 28000
na respectiva linha de manutenção.

Return (não exit) é usado em todo ponto de reexecução. Um `exit` no nível
superior do script encerra o processo PowerShell hospedeiro, o que fecharia
o próprio shell do usuário quando o script é invocado via `irm | iex` no
console não administrativo dele.

O `-AllUsers` é levado pelas três reexecuções (a materialização de busca
única, a cópia elevada e a reexecução no PowerShell 7). Sem ele, uma
execução assistida não instala um `windows_exporter` ausente: o executor de
testes instala esse serviço para a máquina no seu primeiro ciclo, de modo
que o instalador apenas atualiza um exporter que já existe. O `-AllUsers` e
uma execução não assistida também instalam um ausente.

Uma execução assistida sem `-AllUsers` que começa sem elevação, de uma
conta do grupo Administradores, primeiro instala um Git ou GitHub CLI
ausente com `winget install --scope user`, antes do aviso do UAC; a cópia
elevada então os encontra e os atualiza onde estão. Uma instalação por
usuário que falha chega à cópia elevada como um parâmetro interno e é
listada entre os problemas da execução, e a cópia elevada instala esse
pacote para a máquina. Quando o aviso do UAC é respondido com as
credenciais de outra conta, a cópia elevada roda como essa conta, não vê
os pacotes da primeira conta e diz isso. O Tesseract continua para a
máquina até que um hospedeiro mostre que o instalador dele roda sem
elevação e onde ele coloca os arquivos. Com
`-AllUsers`, o Git e o GitHub CLI são instalados com `--scope machine`;
sem um escopo o winget escolhe um, e os dois publicam um instalador de
escopo de usuário.

O WinGet fornece os pacotes atuais do Tesseract com o identificador
`tesseract-ocr.tesseract`. O instalador preserva instalações antigas que
o WinGet não consegue associar a esse pacote. Ele avisa quando não consegue
verificar a versão ativa ou quando ela não inclui as correções da
[versão 5.5.5](https://github.com/tesseract-ocr/tesseract/releases/tag/5.5.5).
A versão disponível no WinGet pode ser anterior a essa atualização de segurança.

Uma execução assistida sem `-AllUsers` primeiro pergunta se algo que ela
faz precisa de um token de Administrador: o winget lista o PowerShell 7, o
ADK, o QEMU e o Tesseract; o serviço `vmms` e o Gerenciador do Hyper-V estão
presentes; e o checkout não tem nenhuma pasta de `test\status` que um
executor de testes escreve (`runtime`, `perf`, `log`, `extension`,
`captures`, `ssh`) e o `~\.yuruna` não tem pasta `host-repair` nem
`host-refresh`; e o checkout e seu `.git` pertencem a esta conta. Um
executor sempre roda elevado, e ainda não se mostrou em um hospedeiro se uma
execução sem elevação consegue mover ou restaurar o que ele deixou, então só
uma execução elevada mexe nesse estado. Um checkout que uma execução elevada
clonou pertence a outro dono que não o token sem elevação desta conta, e o
git recusa esse repositório ("dubious ownership"), então uma execução
elevada o atualiza. Quando tudo
isso vale, a execução fica sem elevação: sem aviso do UAC, sem DISM, sem
atualização do PowerShell depois da execução, sem remoção de VMs de teste e
sem o Gerenciador do Hyper-V. Ela atualiza só os pacotes instalados para
esta conta (`winget list --scope user`), instala para esta conta um pacote
ausente, deixa os da máquina em sua versão para a lista final de versões
mais novas, e seus próximos passos dizem que o executor e o
`Enable-TestAutomation.ps1` precisam de uma janela elevada. Nos outros
casos ela se reexecuta elevada e nomeia o que precisa do token.

<a id="429fb30b-001c"></a>

### Fixação de winget --source winget

Sem `--source winget` em toda chamada, o winget busca em todas as fontes
registradas (incluindo a msstore) e falha duro quando uma delas tem um
certificado de servidor obsoleto ou não confiável, mesmo que o pacote
tenha sido encontrado na fonte `winget` confiável. Visto na prática como:

```
Failed when searching source: msstore
0x8a15005e : The server certificate did not match any of the
             expected values.
```

Quando isso acontece, o winget se recusa a escolher uma fonte
automaticamente e aborta com "Please specify one of them using the
`--source` option to proceed." A fixação contorna a desambiguação.

<a id="429fb30b-001d"></a>

### Chamada direta ao DISM.exe, não Get-/Enable-WindowsOptionalFeature

`Get-WindowsOptionalFeature` / `Enable-WindowsOptionalFeature` despacham
para o provedor DISM via COM, e em algumas sessões do pwsh 7 a classe COM
não resolve, com `Class not registered` (HRESULT `0x80040154`). Isso
encerra o script nas reexecuções; e quando o
`-ErrorAction SilentlyContinue` silencia o erro na primeira execução, o
`$feature` retornado se torna `$null` e a etapa de habilitação é pulada sem
que o usuário perceba, deixando o Hyper-V desligado. O `DISM.exe` é uma
ferramenta Win32 simples, sem dependência de COM, e é o que os cmdlets
encapsulam internamente.

<a id="429fb30b-001e"></a>

### Verificação cruzada do "Enabled" do DISM com a presença do vmms

O `DISM /Enable-Feature` muda o State para `Enabled` imediatamente, mas os
*componentes* do Hyper-V (serviço `vmms`, `virtmgmt.msc`) só são
implantados depois que o reinício pendente acontece. Em uma segunda
passada antes desse reinício, o `/Get-FeatureInfo` ainda diz `Enabled`
mesmo que nada funcione de fato -- e o harness de testes falharia ao
iniciar o `virtmgmt.msc` com "file not found". O instalador cruza o
`Enabled` do DISM com a presença de `vmms` e `virtmgmt.msc`; se algum
estiver faltando, o script trata como recém-habilitado e define
`$script:RestartNeeded`, para que o caminho "RESTART REQUIRED" do bloco
finally dê ao usuário uma mensagem clara.

<a id="429fb30b-001f"></a>

### try/catch/finally com banner de resumo

Todo caminho de instalação (sucesso, falha, reinício pendente) é envolvido
em um único `try/catch/finally`. A janela de administrador criada pelo
`Start-Process -Verb RunAs` fecha no instante em que o script sai, e sem o
envoltório qualquer falha (código de saída do DISM, winget diferente de
zero, um throw de um módulo chamado) fecharia a janela antes que o usuário
pudesse ler a mensagem. O bloco finally imprime um resumo claro de
SUCCESS / FAILED / RESTART REQUIRED e -- no caminho de sucesso -- automatiza
a passagem para uma janela pwsh nova com as orientações de NEXT STEPS.

Após o resumo e a espera final limitada, o instalador fecha o log de instalação e
retorna o código 1 quando a instalação não foi concluída. Chamadores
automatizados detectam a falha, e o operador tem tempo para ler sua explicação.

**Resultado da instalação.** Todo instalador (os três hospedeiros) termina gravando
um registro JSON de como a execução correu, para que a automação (um hospedeiro
aninhado, um script de provisionamento) leia o resultado em vez de analisar
o resumo final: `outcome` (`succeeded`, `succeeded-with-issues`,
`restart-required` no Windows para uma execução que teve sucesso com uma
reinicialização pendente, ou `failed`), `exitCode`, a última `step`, cada
problema adiado em `issues`, a `version` instalada e o caminho do `log`. Ele
também indica o `requestId` e a `attempt` da atualização do hospedeiro, se a execução
foi `unattended`, o token `reason` de uma falha não assistida (no macOS também
`clt_missing` para as Command Line Tools ausentes), uma atualização do PowerShell
(`pwshUpgrade`), `restartRequired` e, no macOS e no Ubuntu, `remarks`: tokens que uma
atualização do hospedeiro relata como suas próprias observações, sempre vazio no Ubuntu e no
macOS `brew_update_failed` e `utm_upgrade_deferred`, cada um ao lado de seu problema. Uma execução não assistida o grava
em todos os caminhos, inclusive em uma recusa antes da primeira alteração. Ele é gravado em `~/.yuruna/install-result.json` para a conta que executa
o instalador, com uma cópia ao lado do log da execução como `<log name>.result.json`. A
gravação é de melhor esforço e nunca altera o código de saída do instalador;
no Windows, um erro de término fora do `try` principal (uma recusa da
verificação prévia) ainda grava um registro `failed`.

No Windows, `restartRequired` sinaliza uma reinicialização pendente
independentemente do resultado. Uma instalação que falhou com reinicialização
pendente continua com o resultado `failed`.

<a id="429fb30b-0020"></a>

### Janela de passagem com EncodedCommand

Todas as orientações de NEXT STEPS vivem dentro do banner de boas-vindas da
janela pwsh criada. O console de administrador em que este script está
rodando foi criado pelo bloco de autoelevação via
`Start-Process -Verb RunAs` e fecha no momento em que retornamos, então
qualquer coisa que enviemos com `Write-Output` DEPOIS dessa saída
desaparece antes que o usuário possa ler.

A janela de passagem é iniciada via `pwsh -NoExit -EncodedCommand <base64>`
para contornar todas as armadilhas de quoting de shell no processo criado.
O pwsh.exe espera o payload base64 como bytes UTF-16LE (Unicode). Se a
janela de passagem não abrir, as mesmas orientações são impressas no
console de administrador com um `Start-Sleep` de 60 segundos para manter a
janela legível (sem `Read-Host`, para que um Enter acidental não possa
encerrar tudo antes da hora).

Instalações com falha e instalações que acabaram de habilitar o Hyper-V não
têm janela de passagem. Após o resumo completo, esses caminhos também mantêm
o console elevado aberto por 60 segundos para que as instruções de falha ou
reinício permaneçam legíveis. A espera é limitada; o log de instalação continua
disponível se o operador estiver ausente.

<a id="429fb30b-0021"></a>

### Test-SystemRequirement é silencioso em caso de sucesso

O preflight do Windows só imprime algo quando alguma coisa está abaixo da
linha de base, então um operador em uma máquina testada não recebe ruído
extra. Ele usa `Get-CimInstance` (mais portátil que WMI) e converte
`TotalVisibleMemorySize` (KB) em GB via `/ 1MB`.

<a id="429fb30b-0022"></a>

### Verificação de escala de exibição

O OCR do Tesseract em capturas de tela de VM degrada quando o monitor do
hospedeiro escala acima de 100%. O vmconnect renderiza o framebuffer do
convidado através do compositor com escala de DPI; o bitmap ampliado
derrota a segmentação do Tesseract -- o `waitForText` expira silenciosamente
em um texto que um humano lê sem problema. O Windows 11 recém instalado
(HiDPI, 4K) vem com 125-150% por padrão, então essa armadilha atinge hospedeiros
novos na primeira vez que rodam um ciclo.

O preflight do instalador em
[install/Install-YurunaHyperVHost.ps1](../../install/Install-YurunaHyperVHost.ps1)
(`Test-DisplayScaling`) é **apenas de aviso** -- ele nunca bloqueia a
instalação. Ele lê três fontes de registro que podem sobrescrever o padrão
de 100%:

- `HKCU\Control Panel\Desktop\PerMonitorSettings\<display-id>\DpiValue`
  (escala por monitor; Windows 10/11). O valor é um deslocamento a partir
  de `RecommendedDpiValue` -- 100% mapeia para `-recommended`
  independentemente da escala recomendada do próprio monitor. Cada passo é
  +25%.
- `HKCU\Control Panel\Desktop\LogPixels` (fallback de DPI para todo o
  sistema, para processos sem consciência por monitor). O padrão é 96
  (= 100%).
- `HKCU\Software\Microsoft\Accessibility\TextScaleFactor` ("Tamanho do
  texto" do Windows 11 -- independente da escala de exibição; 100 a 225).

Valores REG_DWORD podem ser assinados (o DpiValue costuma ser negativo). O
instalador usa a mesma reinterpretação de bits UInt32->Int32 que a função
de reset do módulo -- um cast simples para `[int]` em valores com o bit
mais significativo ligado lança `OverflowException`.

A ação de reset correspondente é reexportada por
[test/modules/Test.HostContract.psm1](../../test/modules/Test.HostContract.psm1)
como `Set-WindowsHostConditionSet` (definida em `Test.HostCondition.Windows.psm1`), chamada por
[host/windows.hyper-v/Enable-TestAutomation.ps1](../../host/windows.hyper-v/Enable-TestAutomation.ps1).
Ela escreve 100% nas três fontes e emite linhas de status por monitor via
`Write-Information`. O script Enable-TestAutomation define
`$InformationPreference = 'Continue'` para que essas mensagens cheguem ao
operador (sem isso elas ficam silenciosas, e o próprio cabeçalho do script
mentiria sobre "informar cada ação"). As mudanças entram em vigor depois
que o operador sai e entra de novo na sessão (ou reinicia) --
`Set-WindowsHostConditionSet` emite um lembrete via `Write-Warning` quando
algum valor foi alterado.

O leitor do lado da instalação e o reset do lado do módulo duplicam
deliberadamente a lógica das três fontes em vez de compartilhar uma função
de módulo: o preflight de instalação roda **antes** de o repositório ser
clonado, então ele não pode fazer `Import-Module Test.HostContract`. O
conhecimento compartilhado está nesta seção, não no código.

---

<a id="429fb30b-0023"></a>

## macOS UTM

<a id="429fb30b-0024"></a>

### Pré-requisito do Xcode CLT para o Homebrew

O instalador espera o `xcode-select -p` ter sucesso em um laço de sondagem
porque o `xcode-select --install` dispara um prompt gráfico que o operador
precisa dispensar. Pular isso deixaria o Homebrew incapaz de compilar
qualquer fórmula que só exista em código-fonte.

<a id="429fb30b-0025"></a>

### Detecção de arquitetura do Homebrew

O `brew shellenv` fica em `/opt/homebrew/bin/brew` no Apple Silicon e em
`/usr/local/bin/brew` no Intel. O instalador sonda os dois e faz `eval` do
correto, para que as etapas seguintes vejam o `brew` no PATH
independentemente da CPU.

<a id="429fb30b-0026"></a>

### Reparo de propriedade do Homebrew em ambiente multiusuário

Uma conta de usuário macOS nova em um hospedeiro onde o Homebrew foi instalado
por outra conta herda um `/opt/homebrew` com propriedade mista E
(frequentemente) sem diretório `.git` (Homebrew instalado por tarball).
Toda operação brew subsequente então falha de vez (`not writable`,
`Can't create brew update lock`) ou despeja a cascata de
`fatal: not in a git directory` +
`update-report should not be called directly!` disparada pelo autoupdate
interno do Homebrew dentro de todo `brew install` / `brew upgrade`.

O instalador repara o prefixo na execução atual, em vez de pedir ao
operador que conserte à mão. As credenciais de sudo já estão em cache do
`sudo -v` anterior, então o reparo é silencioso em um hospedeiro instalado
corretamente -- o teste de gravabilidade encurta o caminho para um no-op.

O reparo é disparado por qualquer um de três sinais: a raiz do prefixo não
gravável; nenhum diretório `.git` sob o prefixo (Homebrew instalado por
tarball -- independente de permissões, mas em um hospedeiro multiusuário isso se
correlaciona fortemente com subdiretórios de propriedade mista da
instalação anterior parcial); ou qualquer subdiretório padrão de destino
de escrita não gravável -- uma única verificação de gravabilidade na raiz
do prefixo não pega problemas em subdiretórios como
`etc/bash_completion.d`, `lib/pkgconfig` ou as árvores de
man/completion/locale em `share/*`, então o instalador amostra diretamente
os destinos de escrita de instalação/atualização do brew.

<a id="429fb30b-0027"></a>

### Encerrar o UTM antes da atualização do cask, preservar o cache se estiver rodando

O `brew upgrade --cask utm` exige o UTM fechado. O instalador encerra o UTM
graciosamente via AppleScript (`tell application "UTM" to quit`) e recorre
ao `pkill` se ele se recusar. Se a VM de cache estiver rodando
(veja [Preservar a VM yuruna-caching-proxy-service](#preservar-a-vm-yuruna-caching-proxy-service)),
a atualização do cask do UTM é pulada nesta execução; ela é atualizada na
próxima reexecução, quando o cache estiver parado (ou quando o operador
encerrar o UTM manualmente).

<a id="429fb30b-0028"></a>

### brew_ensure_formula vs brew_ensure_cask

O PowerShell vem da fórmula do Homebrew. O `brew_ensure_formula
powershell` a atualiza quando ela está instalada e a instala quando não
está, também num Mac que já tem o `.pkg` da Microsoft ou um cask antigo do
PowerShell; o Homebrew não publica mais um cask do PowerShell, então a
fórmula é o único build que o instalador adiciona. Uma cópia do `.pkg`
continua instalada, e a região de pisos de versão abaixo faz da cópia mais
nova aquela que o `pwsh` executa.

O instalador também mantém atualizadas a fórmula `python` do Homebrew e a
fórmula `node@24`. O Node 24 corresponde à linha LTS usada pelas cargas de
trabalho dos convidados e fornece `npm` no mesmo pacote.

Uma fórmula que o instalador adiciona só para atingir um piso (o `curl`,
quando o do sistema está abaixo dele) é atualizada em toda execução
seguinte como as outras, pelo `brew_upgrade_if_installed`; ela nunca é
instalada só por estar na lista.

O UTM vem do seu cask. Um UTM arrastado da DMG da versão nunca avança
sozinho, então, quando nenhuma VM de serviço está em execução, o cask
assume essa cópia (`brew install --cask --force utm`): o cask baixa essa
mesma versão, então o pacote mantém seu id e sua assinatura, e as VMs
ficam no contêiner do app, não no pacote. Um UTM da App Store fica com as
atualizações da App Store.

<a id="429fb30b-0029"></a>

### Pisos de versão são reparados, não reportados

O `automation/Yuruna.Requirement.yml` guarda o piso de cada ferramenta que
o instalador gerencia. A execução confere as ferramentas contra ele, repara
o que está abaixo e confere de novo -- duas vezes -- antes que qualquer
coisa chegue ao resumo final. Um operador a quem se pede corrigir uma
versão à mão ao fim de um instalador que segurou o root a execução inteira
está sendo convidado a fazer o trabalho do instalador.

Duas formas explicam quase todo Mac que termina abaixo de um piso, e
nenhuma delas é visível no que o `brew upgrade` imprime:

- **fórmulas keg-only.** O Homebrew instala o `curl` sob
  `$(brew --prefix curl)` e deliberadamente não o linka, então o nome
  continua resolvendo para a cópia da Apple -- que nunca avança além do que
  veio com o SO. O `brew install curl` sozinho não muda nada do que o
  `curl --version` diz. O keg `node@24` também precisa de links funcionais para
  `node` e `npm` quando as versões encontradas estão ausentes ou abaixo do piso.
- **uma ferramenta instalada duas vezes.** O build do PowerShell da
  Microsoft (o `.pkg`) e a fórmula do Homebrew avançam de forma
  independente, e o `pwsh` resolve para o diretório que vier primeiro no
  PATH. O `brew upgrade` então tem sucesso, execução após execução, contra
  um keg que nada de fato executa.

Um piso é julgado pelo que a ferramenta imprime quando é invocada PELO
NOME, então os dois casos são reparados da mesma forma: encontrar a cópia
mais nova que este Mac carrega e fazer o nome resolver para ela. O link vai
para `PATH_LINK_DIR` (`/usr/local/bin`) pelo mesmo motivo que o do
`utmctl` -- o `/etc/paths` padrão o lista, então o executor, o serviço de
status e um `ssh host command` veem todos a mesma ferramenta. Uma cópia
linkada pelo Homebrew que seja mais antiga que a melhor é deslinkada
(`brew unlink`; o keg continua instalado), porque o `brew shellenv` coloca
o bin do brew à frente de `/usr/local/bin` e ela continuaria vencendo. Um
pin só é removido para uma fórmula que já esteja falhando um piso. Um
arquivo real ocupando o caminho do link é movido para o lado com data e
hora, nunca apagado.

O PowerShell é promovido em toda execução, e não só quando falha seu piso:
a fórmula é atualizada no lugar, mas um link que o `.pkg` da Microsoft pôs
em `/usr/local/bin` continua respondendo para todo chamador que nunca
executou `brew shellenv` até ser substituído ali. Por isso a promoção
também confere o próprio link e o refaz quando ele responde uma versão mais
antiga que a da cópia mais nova, mesmo quando este shell já resolve a mais
nova.
O Tesseract usa a mesma verificação do link em toda execução, para que o
executor encontre a cópia do Homebrew depois que o pacote for atualizado.

A segunda passada tenta de novo o que a primeira deixou abaixo, como uma
atualização que falhou uma vez. AES-GCM é uma propriedade do runtime, e não
uma ferramenta própria, então ele é reparado junto com o PowerShell e se
resolve com ele. O que duas passadas não conseguirem alcançar é reportado
JUNTO com o binário para o qual o nome resolve -- um piso que nenhum build
alcança e uma cópia mais nova escondida atrás de uma mais antiga no PATH
são lidos de forma idêntica sem isso.

<a id="429fb30b-003c"></a>

### Versões mais novas são reportadas

Depois da verificação de pisos, o instalador imprime `Newer versions
available` e uma linha por ferramenta cuja própria fonte ainda oferece uma
versão mais nova que a que este Mac executa. Cada linha traz a ferramenta,
a versão instalada e a oferecida, a fonte e o motivo pelo qual esta execução
deixou a ferramenta ali.

As fontes são aquelas de onde o instalador atualiza: o `brew outdated`
para suas fórmulas e o cask do UTM, a versão mais recente do GitHub para um
`pwsh` que o Homebrew não possui, e os pins do `powershell-yaml` e do
PSScriptAnalyzer. Como todas as atualizações já rodaram, uma linha diz o
que esta execução não pôde ou não quis mover. Uma fonte que não responde é
impressa como `unknown`, nunca como atual, e quando nada está atrás uma
única linha `none` diz isso. O relatório é só informativo: nunca soma aos
problemas do resumo final nem muda o código de saída.

<a id="429fb30b-002a"></a>

### As permissões de TCC continuam manuais

O TCC do macOS (Privacidade e Segurança -> Acessibilidade, Gravação de
Tela) exige um clique humano nos Ajustes do Sistema -- nenhum script (nem
mesmo com sudo) consegue alternar a Acessibilidade para outro processo. O
instalador imprime o caminho dos Ajustes do Sistema no banner de NEXT STEPS
em vez de tentar automatizar.

<a id="429fb30b-002b"></a>

### Anúncio do sudo + keepalive

Todo script do Yuruna que precisa de elevação diz isso logo no início. O
anúncio e o próprio pedido de senha do sudo aparecem em amarelo, e o pedido
diz por que o root é necessário e que espera a senha de login da conta nesta
máquina. Antes de pedir, o instalador lista as etapas para as quais precisa de root: sempre
as configurações do hospedeiro (o `host/macos.utm/Enable-TestAutomation.ps1`
precisa de root para as configurações sem as quais um ciclo não começa, e
só executá-lo diz se alguma está pendente), e o Homebrew, o UTM ou o link do
`utmctl` quando faltam. Ele prepara o sudo uma única vez, para que o
instalador do Homebrew e os pós-instaladores dos casks reutilizem todos o
mesmo timestamp. Executado sozinho (à mão, pelo `install/Invoke-YurunaSetup.ps1` ou na
fase de habilitação de uma atualização do hospedeiro), o script de
configurações lê cada configuração primeiro e pede a credencial ele mesmo,
uma vez por processo e com cada escrita que pode fazer na tela, quando a
primeira que precisa de root tem de mudar, ou quando sua entrada do sudoers
não está em vigor (o `sudo -n -l` lista os dois comandos da entrada como
`NOPASSWD` sem uma credencial); com uma credencial que já tem, ele mostra a
mesma lista antes da primeira escrita. A sincronização do relógio é
consultiva e só roda com uma credencial já obtida. Sem `--all-users`, ele não escreve `/usr/local/bin/utmctl`
onde um novo shell de login já encontra o `utmctl` do bundle, como acontece
pelo link do cask no `bin` do Homebrew quando o `/etc/paths.d/homebrew`
coloca esse diretório no `PATH` de todo login; o `--all-users` e uma
execução não assistida escrevem o link como antes. Um
keepalive em segundo plano reexecuta `sudo -n true` a cada 30s para que o
timestamp não expire no meio da instalação enquanto o brew faz suas
próprias chamadas internas de sudo.

O `|| true` no keepalive é essencial: sob `set -e` (topo do arquivo), uma
falha transitória de `sudo -n true` -- por exemplo, uma breve disputa pelo
lock do timestamp enquanto o pós-instalador do brew/cask roda seu próprio
sudo -- mataria o subshell.

Os fluxos padrão do keepalive vão para `/dev/null`, o que também é
essencial. Encerrar o keepalive termina seu subshell, mas não um `sleep 30`
que o subshell já iniciou, e esse `sleep` manteria a saída do instalador
aberta por até 30 segundos depois do fim da execução. Quem lê essa saída,
como um log com `| tee` ou um fixture de teste, esperaria esse tempo pelo
fim. O laço não imprime nada, então nenhuma saída se perde.

Um único trap de `EXIT` (`yuruna_install_cleanup`) libera o keepalive do
sudo E remove os caminhos temporários da execução em todo caminho de saída:
conclusão normal, Ctrl+C, aborto por `set -e`.

<a id="429fb30b-002c"></a>

### Ativar o PATH do Homebrew no shell do chamador

O instalador roda em seu próprio subshell, então `brew`, `pwsh` e `git` do
Homebrew ainda não são visíveis para o shell em que o usuário colou o
comando curl. O banner de NEXT STEPS diz a ele para abrir uma nova janela
do Terminal ou rodar `eval "$($BREW_PREFIX/bin/brew shellenv)"` para
corrigir a sessão atual.

---

<a id="429fb30b-002d"></a>

## Ubuntu KVM/libvirt

<a id="429fb30b-003d"></a>

### sudo apenas para as etapas que precisam dele

Antes da primeira alteração, uma execução assistida lista as etapas de nível
de máquina para as quais precisa de root, com uma sonda que não precisa de
privilégio para cada uma: um pacote do conjunto que o `dpkg` não informa como
`install ok installed` ou `hold ok installed`, o `gh` ausente, o `libvirtd` ou o
`virtlogd` não habilitados ou parados (um serviço ocioso por trás de um
socket ativo conta como em execução), a conta fora de `libvirt` ou `kvm`, a
rede `default` inativa ou sem autostart e, na plataforma AMD, um `python3`
que encobre o do sistema. Uma sonda que não consegue decidir lista a sua
etapa. A execução pede o `sudo` uma vez, depois da lista, e somente quando a
lista não está vazia; uma conta que não pode elevar é então recusada antes
que algo mude.

Dois tipos de etapa são julgados depois do checkout, porque aquilo com que
comparam vive nele: os mínimos de versão (PowerShell, as ferramentas do
conjunto de pacotes, o curl, o qemu-img e o git da plataforma AMD) e a
concessão do sudoers para a identidade DHCP da bridge. Uma etapa assim pede
nesse momento, uma vez; um pedido recusado fica registrado como problema e a
execução segue até o relatório final. A concessão está em vigor quando a
listagem `sudo -n -k -l` da própria conta traz o comando da regra como
`NOPASSWD`, com qualquer nome de bridge. Substituir um arquivo que contém
outra regra imprime `yuruna-bridge-pin: <previous> -> <new>` e mantém o
arquivo anterior ao lado, com um nome que contém um ponto, que o `sudo` não
lê.

Uma execução sem credencial não atualiza o índice do apt nem atualiza
pacotes; um bloco final "Not performed" lista cada etapa deixada de fora,
com o seu comando. O `--all-users` (ou `YURUNA_ALL_USERS=1`, também como
`bash -c "$(curl ...)" --all-users`) pede o `sudo` no início e executa todas
as etapas, como quer um administrador que prepara um hospedeiro para todas
as contas. Uma execução não assistida ignora a opção e executa todas as
etapas.

<a id="429fb30b-002e"></a>

### Trap de ERR + rastreamento de _yuruna_step

Sob `set -euo pipefail` o shell encerra silenciosamente no primeiro comando
com retorno diferente de zero, deixando o operador sem meio de ver por que
uma sonda falhou (por exemplo, depois de "Refreshing apt index").

O `log()` registra a fase atual em `$_yuruna_step`. O trap `ERR` dispara
antes da saída e imprime a localização (`$BASH_LINENO[0]`), o comando
(`$BASH_COMMAND`) e o status de saída capturado. A próxima falha é
acionável em vez de silenciosa.

<a id="429fb30b-002f"></a>

### Preflight de virtualização da CPU (vmx/svm)

A aceleração KVM exige Intel VT-x ou AMD-V. O preflight obrigatório faz
grep de `vmx|svm` em `/proc/cpuinfo` -- sem aceleração o harness de testes
é inutilizável, então o instalador se recusa a queimar tempo com trabalho
de apt/repositório quando o hospedeiro não pode hospedar VMs. Em hospedeiros aarch64,
onde o `/proc/cpuinfo` não expõe `vmx`/`svm`, a verificação delega para a
asserção pós-instalação de `/dev/kvm` no preflight final.

<a id="429fb30b-0030"></a>

### Atualizar o índice do apt ANTES de sondar por qemu-system-<arch>-hwe

Em uma imagem nova, o cache do apt pode ainda não saber que a variante
`-hwe` existe, e a sonda cairia para o pacote base mesmo com a HWE
disponível. O `apt-get update -q` (um quiet, não `-qq`) mantém visíveis os
avisos do apt e os erros de conectividade. Com `-qq`, um mirror travado ou
uma falha de verificação de assinatura aborta o script sem nenhuma saída,
tornando a saída silenciosa "logo depois de Refreshing apt index"
impossível de diagnosticar sem reexecutar com `-x`. Uma execução sem
`--all-users` que não tem credencial pula a atualização.

<a id="429fb30b-0031"></a>

### Divisão do qemu-kvm no Ubuntu 26.04 (resolute)

`qemu-kvm` é um pacote VIRTUAL a partir do Ubuntu 26.04 -- o apt se recusa
a escolher automaticamente entre `qemu-system-<arch>` e
`qemu-system-<arch>-hwe`. O instalador usa por padrão a variante GA (não
HWE): ela puxa o `ubuntu-virt`, que é o MESMO guarda-chuva do qual o resto
dos nossos pacotes (`libvirt-daemon-system`, `libvirt-clients`, `ovmf`,
`qemu-utils`, `virtinst`) depende. A variante `-hwe` depende de
`ubuntu-virt-hwe`, que *Conflicts* com `ubuntu-virt`, então qualquer
tentativa de usar `-hwe` mantendo o resto da pilha no ramo GA produz um
erro de "two conflicting assignments" do apt. Sobrescrita pelo operador:
`YURUNA_QEMU_PKG=qemu-system-x86-hwe` para tentar o `-hwe` mesmo assim,
assim que um LTS futuro distribuir libvirt e ovmf `-hwe` correspondentes.

<a id="429fb30b-0032"></a>

### apt com simulação primeiro

O instalador roda o solucionador do apt em modo `--simulate` PRIMEIRO. Se
existir um conflito de dependências -- por exemplo, o qemu `-hwe` puxando
`ubuntu-virt-hwe` contra o `ubuntu-virt` do resto da pilha -- ele aparece
aqui ANTES de começarmos a instalar qualquer coisa, com o mesmo
diagnóstico "X depends Y but it is not going to be installed" que a
instalação real emitiria. O `set -e` + o trap de ERR significam que uma
saída diferente de zero do apt-get imprime o bloco de aborto nomeando esta
etapa. A simulação não altera nada, então roda com a conta que instala, sem
`sudo`.

<a id="429fb30b-0033"></a>

### Atualização do osinfo-db a partir do pagure

O `osinfo-db` distribuído pelo apt no Noble pode ser anterior ao lançamento
do Ubuntu 24.04, então o `virt-install --osinfo list` pode não incluir
`ubuntu24.04` mesmo depois de o pacote apt estar instalado. Os scripts por
convidado já recorrem a `linux2022` quando a variante precisa está
faltando, mas o operador fica melhor servido com o ajuste apropriado do
hipervisor.

Atualização upstream de melhor esforço: raspar
`releases.pagure.org/libosinfo/` em busca do `osinfo-db-YYYYMMDD.tar.xz`
mais recente, baixá-lo e importá-lo para todo o sistema via
`osinfo-db-import --local` (que escreve em `/usr/local/share/osinfo`, onde
o libosinfo busca incondicionalmente no Ubuntu) quando a execução tem uma
credencial do `sudo`, e para o banco da própria conta com `--user` caso
contrário ou quando a importação no sistema falha: o `virt-install` roda com
essa conta. Qualquer falha (sem rede,
pagure.org fora do ar, tarball malformado) emite uma linha de `warn` e
segue em frente.

A busca de variante usa uma correspondência por regex contra a saída de
`virt-install --osinfo list`. Cada linha é `<canonical-id>, <alias1>
<alias2>` -- então um `grep -qx 'ubuntu24.04'` ingênuo nunca corresponde,
porque a linha na verdade é `ubuntu24.04, ubuntunoble`. O
`osinfo_has_variant` remove a cauda de aliases antes de fazer a
correspondência exata -- uma correspondência exata ingênua mascara o
sucesso da importação upstream e mantém o aviso sendo impresso
perpetuamente.

<a id="429fb30b-0034"></a>

### PowerShell via apt ou tarball conforme a arquitetura

Uma execução sem `--all-users` em um hospedeiro sem PowerShell o instala
apenas para a conta, sem `sudo`: o tarball verificado da release
desempacotado em `~/.local/opt/microsoft/powershell/7`, um único diretório
seja qual for a versão, e ligado como `~/.local/bin/pwsh`. A execução coloca
esse diretório no seu próprio `PATH`, um novo shell de login o recebe do
`~/.profile` da distribuição, e o `Enable-TestAutomation.ps1` dá à unidade
do controlador do hospedeiro uma linha `PATH` para ele (todo outro
hospedeiro mantém a sua unidade inalterada). As atualizações e o reparo de
mínimo dessa cópia também não precisam de `sudo`, e a atualização do
hospedeiro a atualiza no lugar. Um hospedeiro que já tem PowerShell o mantém
onde está. As fontes para a máquina inteira, abaixo, servem ao
`--all-users` e a uma execução cuja cópia própria não pôde ser instalada,
que pede o `sudo` nesse momento.

No x86_64, o instalador tenta cada fonte por vez até que o `pwsh` responda:
o repositório apt da Microsoft para a release do hospedeiro; o `.deb` que a
release do PowerShell no GitHub publica, conferido com o `hashes.sha256`
dessa release e instalado pelo apt; a suíte apt do Ubuntu 24.04 da
Microsoft; e o tarball da release. Quando a suíte da Microsoft para a
release do hospedeiro não oferece um pacote estável `powershell`, o
hospedeiro recebe o `.deb` da release, o mesmo arquivo que o repositório
24.04 da Microsoft serve para essa versão; o apt o instala, de modo que o dpkg registra a
versão que está em disco. O aarch64 não tem pacote apt da Microsoft, então
o instalador usa o tarball do PowerShell sob `/opt/microsoft/powershell/7`
com um symlink `/usr/local/bin/pwsh`. O `.deb` da release e o tarball
resolvem a release estável mais recente seguindo o redirecionamento de
`/releases/latest` (o PowerShell publica tarballs linux-x64 e linux-arm64,
arquivos `.deb` amd64 e arm64 e `hashes.sha256` para toda release GA);
defina `PWSH_VERSION` para fixar uma release específica em uma compilação
reproduzível ou sem acesso à rede.

Os dois downloads repetem a tentativa como a consulta da release mais
recente faz (três novas tentativas, com cinco segundos entre elas e um
limite de conexão de 15 segundos); uma tentativa pode levar 15 minutos, e
nenhuma nova tentativa começa depois de passados 15 minutos. Cada download,
e com ele o `hashes.sha256` da release, é gravado à medida que chega em um
diretório sob `/tmp` em que só o root pode gravar, e o arquivo é conferido
ali com essa lista, de modo que o arquivo que o apt ou o tar lê como root é
o arquivo que foi conferido. Nenhum dos dois arquivos fica onde outro
processo da conta do operador poderia trocá-lo, e o root não abre nada que
essa conta possa gravar. Essa conta ainda decide quais ferramentas `curl` e
de checksum rodam e que configuração do curl elas leem; assim, isso
estreita o que os outros processos dela podem fazer, em vez de impedi-lo. O
apt instala o `.deb` com `--reinstall`, de modo que arquivos que não
conferem mais com o que o dpkg registrou são substituídos, e espera até 120
segundos por uma trava do dpkg que outra execução do apt, como uma
atualização automática, detém. Um pacote que o operador retém nunca é
entregue ao apt desse modo: o apt reinstala um pacote retido na mesma
versão, e o dpkg então desfaz a retenção.

A suíte 24.04 da Microsoft só é adicionada em hospedeiros Ubuntu -- nunca em
outra distribuição, como o Debian da plataforma AMD Ryzen AI --, e só quando
nenhuma fonte apt do hospedeiro oferece `powershell`, e só para esse pacote. O instalador grava
`/etc/apt/sources.list.d/yuruna-powershell-noble.sources`; um pin,
`/etc/apt/preferences.d/yuruna-powershell-noble.pref`, que dá prioridade
-1 a todos os demais pacotes dessa suíte; e a chave que assina a suíte,
conferida com a sua impressão digital fixada, como
`/etc/apt/keyrings/yuruna-powershell-noble.gpg`. Os três arquivos são
removidos assim que outra fonte apt oferece `powershell` -- a Microsoft
publicando-o para a release do hospedeiro -- e quando `apt-get update`
falha com eles configurados, de modo que a suíte nunca interrompe uma
execução. Os arquivos de fonte da Microsoft do próprio operador nunca são
tocados.

Ao atualizar a impressão digital fixada da suíte, `gpg --list-packets` no
arquivo `InRelease` identifica a chave de assinatura.

Essas fontes instalam o `pwsh` quando ele está ausente. Uma nova execução
também leva um PowerShell instalado à release mais recente que a sua
própria fonte oferece, de modo que um hospedeiro não fica na release que
recebeu primeiro. Um pacote `powershell` do repositório da Microsoft entra
na lista de pacotes do apt, a menos que o operador o retenha com
`apt-mark hold` ou que o apt não consiga instalar o candidato que uma fonte
oferece; em qualquer dos casos ele fica fora da lista e é citado no
relatório final. Assim que o repositório está em disco, pede-se ao snapd
que atualize um snap do PowerShell. O pacote da Microsoft, quando o apt o
deixou mais antigo que a release mais recente do GitHub (ou que
`PWSH_VERSION`, quando definido), avança pelo apt a partir do `.deb` da
release e, em seguida, das fontes apt da Microsoft. A release mais recente
é a que o GitHub marca como a mais recente, inclusive uma nova linha
secundária. Um pin do apt não impede o `.deb` da release; só o
`apt-mark hold` o impede. Cada execução também confere com `dpkg -V` os
arquivos que o pacote da Microsoft instala sob
`/opt/microsoft/powershell/7`: arquivos ali que não conferem mais com o que
o dpkg registrou -- um tarball desempacotado sobre o pacote os deixa assim
-- são substituídos pelo apt a partir de um `.deb` de release: o da release
mais recente quando o pacote está atrás dela; caso contrário, o da versão
que o `pwsh` responde. Um arquivo fora dessa árvore não conta: em uma
instalação mínima do Ubuntu, a própria configuração `path-exclude` do dpkg
deixa de fora a página de manual do pacote, e nenhuma reinstalação a
restaura. Um pacote retido é citado no resumo final com
`sudo apt-mark unhold powershell`. Uma cópia de tarball
sob `/opt/microsoft/powershell/7` é substituída pelo tarball verificado.
Nada volta a uma versão anterior, um pacote retido fica como está e nenhum
tarball é desempacotado sobre o pacote da Microsoft, cujos arquivos
compartilham esse diretório. Um pwsh de qualquer outra fonte fica como está
e é citado no relatório final. Só então a execução lê o piso do PowerShell
em `automation/Yuruna.Requirement.yml` e eleva o interpretador até ele, se
ainda estiver abaixo: pede-se primeiro ao snapd que atualize um PowerShell
que ele possua, de modo que o hospedeiro mantenha a procedência que seu
operador escolheu, e só um canal que não consiga alcançar o piso cai para
as fontes acima. O repositório apt da Microsoft do próprio hospedeiro só é
consultado quando nenhum pacote está instalado, porque a lista de pacotes
já o consultou sobre um pacote instalado, e nada é instalado quando a
release que o reparo instalaria (`PWSH_VERSION`, ou a mais recente do
GitHub) está ela própria abaixo do piso. Nenhuma dessas fontes substitui um
pacote que o operador retém; o resumo final o cita com
`sudo apt-mark unhold powershell`.

Cada fonte é julgada pela versão que o `pwsh` responde depois, nunca pelo
seu código de saída: o apt sai com 0 e "already the newest version" para um
pacote que nenhuma fonte apt oferece em versão mais nova. O pacote da
Microsoft instala `/usr/bin/pwsh` e o tarball cria o link
`/usr/local/bin/pwsh`; o PATH padrão coloca ambos à frente de `/snap/bin`,
então a cópia mais nova vence o nome sem que a mais antiga seja removida.
Uma fonte que desiste encerra a própria tentativa, não a instalação nem a
fonte seguinte -- o hospedeiro ainda tem um interpretador funcional, e o
resumo final carrega a versão em que ele ficou preso e por que cada fonte
não bastou.

<a id="pisos-de-versão-em-um-host-ubuntu"></a>

<a id="429fb30b-0035"></a>

### Pisos de versão em um hospedeiro Ubuntu

Em hospedeiros Ubuntu comuns, as fontes do PowerShell podem estar à frente do
repositório; as demais ferramentas gerenciadas chegam pelo `apt`, limitado à
versão Candidate. Um repositório LTS congela números de versão upstream e
retroporta correções. Repetir `apt-get install` não atualiza um pacote já
atual. Os mínimos em `automation/Yuruna.Requirement.yml` descrevem o
repositório suportado selecionado, sem prometer a última versão upstream. O
nível de correções de segurança é uma questão separada do número upstream.

Um piso é a versão mais antiga que o framework aceita, não a versão em que um
hospedeiro deve ficar: o instalador leva cada ferramenta que gerencia à release
mais recente que a sua fonte oferece e termina com um relatório "Newer versions
available". O relatório lista cada ferramenta gerenciada cuja fonte oferece uma
versão mais nova que a instalada depois da execução -- o Candidate do apt, a
release mais recente do GitHub para qualquer PowerShell que não seja um snap
(um pacote que nenhuma fonte apt contém é o seu próprio Candidate), o snapd, as
versões fixadas dos módulos e o kernel.org para o Git da plataforma AMD -- com
o motivo pelo qual a execução não a atualizou. Quando o instalador tem acesso
ao sudo, um `gh` gerenciado pelo apt pode ser atualizado para um Candidate
mais recente e instalável. Um pacote retido ou uma cópia fora do apt continua
com seu gerenciador atual. Uma consulta que não responde aparece como
`unknown`, nunca como atual, e o relatório nunca faz a execução falhar. Um
pacote instalado, que não seja o PowerShell, cuja única origem é o próprio
registro do dpkg também aparece como
`unknown (no configured apt source offers <package>)`, porque o apt não sabe
dizer se existe algo mais novo. Um PowerShell abaixo do seu piso aparece
como `unknown` quando a release mais recente do GitHub também é mais antiga
que o piso, de modo que o relatório nunca chama de atual o que a
verificação do piso chama de antigo, e um PowerShell que a execução não
conseguiu avançar traz o motivo mesmo quando o GitHub não respondeu.

O Ubuntu 24.04 e o 26.04 fornecem as correções do Tesseract descritas no
[USN-9221-1](https://ubuntu.com/security/notices/USN-9221-1) por meio do
Ubuntu Pro ESM Apps. As bibliotecas afetadas mantêm o número da versão
exibido pelo Tesseract, por isso o instalador confere a revisão do apt
quando encontra o pacote da distribuição.

A plataforma AMD Ryzen AI Developer usa Debian trixie. Seu repositório base
não alcança todos os mínimos baseados no Ubuntu. O instalador obtém curl e
qemu-img de trixie-backports e compila uma versão verificada do Git quando
precisa instalá-lo a partir do código-fonte. O alvo dessa compilação é o Git
2.56.1, e o reparo também atualiza a versão 2.53.0 que o instalador anterior
compilou em `/usr/local/bin`. O Python deve continuar sendo o interpretador
do sistema: os pacotes ROCm fixam sua ABI, e as ferramentas libvirt e de
ambiente gráfico precisam dos módulos `libvirt` e `gi` instalados nele. A
verificação final dessa plataforma omite o Python, pois o instalador não pode
atualizá-lo com segurança.

Um CPython independente ligado a `/usr/local/bin/python3` pode ocultar
`/usr/bin/python3` e impedir o `virt-install` antes da inicialização de qualquer
VM. A limpeza só ocorre quando esse link `python3` aponta para `/opt/cpython`;
remove os links de versão correspondentes e o diretório da versão gerenciada.
Outros runtimes, ambientes e instalações sem diretório de versão permanecem
intactos. A verificação da origem do link protege os interpretadores gerenciados
pelo operador.

<a id="429fb30b-0036"></a>

### ACL de travessia do libvirt-qemu em $HOME

As imagens de nuvem do Ubuntu 24.04 criam `/home/<user>` com modo 0750, o
que impede o usuário `libvirt-qemu` (uid 64055, gid kvm), que executa os
processos qemu dos convidados, de atravessar `$HOME` para alcançar os
arquivos de disco das VMs. O `virt-install` então falha com "Cannot access
storage file ... Permission denied". O instalador aplica a ACL POSIX
apenas de travessia (`setfacl -m u:libvirt-qemu:--x "$HOME"`, executado
pela conta dona de `$HOME`, portanto sem `sudo`) logo no início, para que o operador não descubra isso na primeira vez que o
`New-GuestVM.ps1` rodar.

O preflight final verifica se o `libvirt-qemu` consegue de fato alcançar
arquivos sob `$HOME` criando um arquivo de sonda com `mktemp` (modo 0644 --
o padrão 0600 do `mktemp` sempre falharia na leitura entre usuários,
independentemente da travessia) e então `sudo -u libvirt-qemu test -r
<probe>`. O teste isola a questão da travessia de diretório da questão do
modo do arquivo. Uma execução sem credencial lê, em vez disso, a lista de
acesso de `$HOME` (ou o seu bit de execução para outros), o que mostra a
concessão sem prová-la, e avisa isso.

<a id="429fb30b-0037"></a>

### Rede default do libvirt -- iniciar + autostart

A rede NAT `default` (`192.168.122.0/24`) é distribuída pelo
`libvirt-daemon-system`, mas começa desabilitada. O instalador garante que
ela esteja com autostart + no ar, para que o `virt-install` possa anexar
convidados sem um `virsh net-start` manual. Uma execução sem credencial lê a
rede pelo grupo `libvirt` (com `sg libvirt` quando a sessão é anterior à
participação no grupo) e a altera somente quando a lista a nomeou; uma rede
ausente é relatada, não redefinida.

<a id="429fb30b-0038"></a>

### Preflight final — toda verificação é um requisito obrigatório

Até a seção de preflight, o instalador APLICOU configuração. O preflight
VERIFICA se o hospedeiro de fato chegou ao estado de que o
`Start-TestRunner.ps1` precisa. O script coleta todas as falhas para que o
operador veja a lista completa de pendências de uma vez, em vez de
corrigir-e-reexecutar N vezes. Uma instalação parcial é pior que nenhuma
instalação -- execuções subsequentes veem "parece configurado" e pulam
etapas que as teriam reaplicado.

As verificações cobrem: `kvm-ok`, o dispositivo de caractere `/dev/kvm`, a
participação em grupos em `/etc/group` (o conjunto de grupos obsoleto do
shell pai é problema do operador, exposto como uma dica de NEXT STEPS), os
serviços systemd `libvirtd` + `virtlogd` ativos (ou ociosos por trás de um
socket ativo), o usuário de sistema
`libvirt-qemu` presente, a rede `default` do libvirt rodando + com
autostart, a ACL de travessia de `$HOME` do `libvirt-qemu` funcionando na
prática, o construtor de seed do cloud-init (`genisoimage` ou
`cloud-localds`), o `pwsh` no PATH, o `virt-install` no PATH, as variantes
do osinfo-db que os scripts por convidado pedem, o firmware UEFI
específico da arquitetura (`ovmf` / `qemu-efi-aarch64`), swtpm +
swtpm_setup, e o GitHub CLI no PATH.

<a id="429fb30b-0039"></a>

### GitHub CLI via repositório apt cli.github.com

O `gh` não está fixado em uma versão atual no archive padrão do Ubuntu. O
instalador segue a instalação recomendada pelo cli.github.com via
repositório apt: keyring sob `/etc/apt/keyrings`, fonte do repositório sob
`/etc/apt/sources.list.d`, e então `apt-get install gh`. Idempotente nas
reexecuções -- um keyring ou arquivo de lista de fontes existente resulta
em no-op. O binário fica no PATH, mas sem autenticação -- rode
`gh auth login` uma vez por hospedeiro.

<a id="429fb30b-003a"></a>

### sg libvirt para a limpeza da primeira execução

A limpeza do `Remove-TestVM.ps1` roda logo depois de `usermod -aG
libvirt $USER`, então o conjunto de grupos do shell atual ainda não inclui
`libvirt` e uma chamada direta de `pwsh -File` herdaria o conjunto de
grupos obsoleto e falharia com "Permission denied" em
`/var/run/libvirt/libvirt-sock`. O `sg libvirt -c "pwsh ..."` roda um
subshell com libvirt como grupo suplementar efetivo, o que funciona no
instante em que `/etc/group` tem a participação -- sem exigir novo
login.

O `getent group libvirt` lê `/etc/group`, que o `usermod -aG` acabou de
atualizar. Não use `id -nG` aqui: ele reflete o conjunto de grupos vivo e
obsoleto DESTE shell e forçaria o fallback de pwsh direto na primeira
execução.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Última revisão: 2026.12.14

Voltar para [Yuruna](../../README.md)
