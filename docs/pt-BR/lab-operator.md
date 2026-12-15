<a id="42383647-0001"></a>

<a id="guia-do-operador-de-laboratório-yuruna"></a>

# Guia do operador de laboratório

Procedimento para iniciar um laboratório Yuruna: várias máquinas
compartilhando um proxy de cache, armazenamento de grupo e de
stash apoiado em NAS e um serviço de controle do grupo, organizadas em grupos que
executam, cada um, seus próprios repositórios de framework e de projeto.

A [Seção A: Início rápido](#seção-a-início-rápido) é a sequência
completa de comandos -- primeiro os serviços compartilhados, depois
máquina por máquina. A [Seção B: Aprofundamento](#seção-b-aprofundamento)
explica cada etapa. O guia termina com um exemplo prático de
[divisão em dois grupos](#dois-grupos-executando-dois-projetos-diferentes).

Pré-requisito: toda máquina do laboratório concluiu o
[guia do operador](../operator.md) até A.2 (conectada como o usuário de
teste). Os serviços compartilhados são provisionados uma única vez, na
máquina mais potente; todas as outras máquinas apontam para eles.

> **Atalho para o hospedeiro Syzygy.** [install/Invoke-YurunaSetup.ps1](../../install/Invoke-YurunaSetup.ps1)
> executa a metade de serviços compartilhados deste início rápido --
> [A.1](#a1-habilitar-a-automação-de-testes-todas-as-máquinas)-[A.6](#a6-subir-a-primeira-máquina)
> -- como um único comando guiado:
>
> ```
> pwsh install/Invoke-YurunaSetup.ps1    # choose "Lab"
> ```
>
> Ele executa os scripts abaixo no hospedeiro Syzygy. Em cada máquina que vai entrar,
> execute a configuração e escolha **Join an existing Syzygy lab?** ou siga
> as etapas manuais em [A.7](#a7-inscrever-cada-máquina-adicional).
> Reexecutar no hospedeiro Syzygy adota VMs
> de serviço saudáveis; `-Rebuild` as substitui (~15 minutos para o
> proxy). Cobertura, `-WhatIf` e execuções não assistidas:
> [B.0](#42383647-000b).

---

<a id="42383647-0002"></a>

## Seção A: Início rápido

"Elevado" significa um PowerShell de Administrador no Windows.
Execute os comandos a partir da pasta `yuruna`. A única
exceção no Windows é `install/Invoke-YurunaSetup.ps1`: inicie-o em qualquer
PowerShell e ele se relança elevado uma vez, logo no começo.

**No macOS e no Ubuntu, não coloque `sudo` na frente destes scripts.**
Eles rodam sem elevação e pedem `sudo` para as operações que precisam.
Rodar um deles como root deixa os arquivos com dono root. No macOS,
o root também não tem sessão gráfica, então o registro no UTM, o
`utmctl` e o watchdog de diálogos falham; o UTM, rodando como você,
não consegue abrir os arquivos do root. Restaure a propriedade dos artefatos
afetados e execute de novo sem elevação. Os diretórios de imagens e bundles
do UTM são `~/.yuruna/image` e `~/.yuruna/guest.nosync`. No Ubuntu, os
diretórios de imagens e VMs do KVM ficam em `host-data`
dentro do checkout.

<a id="42383647-0003"></a>

### A.1 Habilitar a automação de testes (todas as máquinas)

Em cada máquina do laboratório: elevado no Windows; sem `sudo` no macOS e no Ubuntu
([B.1](#b1-habilitar-a-automação-de-testes-todas-as-máquinas)):

```
pwsh test/lab/Enable-TestAutomation.ps1
```

No Windows, saia e entre novamente na sessão se ele relatar mudanças de
escala de exibição.

**Caminho guiado** -- no hospedeiro Syzygy, `install/Invoke-YurunaSetup.ps1` executa esta etapa
(pulada se a máquina só hospeda serviços). Todas as outras máquinas do
laboratório executam o comando acima manualmente.

<a id="42383647-0004"></a>

### A.2 Criar o armazenamento do laboratório

Execute onde o armazenamento fica -- em uma máquina que monta o caminho
do NAS, ou na máquina de serviços compartilhados se não houver NAS
([B.2](#b2-armazenamento-do-laboratório-compartilhamentos-pool-e-stash-idealmente-em-um-nas)).

**Armazenamento nesta máquina (sem NAS)** -- um único comando faz tudo
(pastas, contas, compartilhamentos, montagens, configuração). Elevado no
Windows; no macOS e no Ubuntu execute-o **sem** `sudo`:

```
pwsh test/lab/New-LocalLabStorage.ps1
```

Ele pergunta apenas onde o armazenamento deve ficar (sugerindo um padrão
por sistema operacional), chama `New-Lab` e grava `networkStorage.*` e
as entradas do cofre -- depois pule para o último parágrafo desta etapa.
Um laboratório posterior na mesma máquina precisa apenas de
`pwsh test/lab/New-Lab.ps1 -Name <lab-name>` -- ele reaproveita as pastas
e as contas que já estão aqui.

**Armazenamento em um NAS ou em um servidor de arquivos separado** --
crie as pastas e o cofre do laboratório aqui, depois crie as contas e
conceda as permissões de compartilhamento **naquele dispositivo**:

```
pwsh test/lab/New-Lab.ps1 -Name <lab-name> -Root <storage-root>
```

`<lab-name>` é minúsculo (letras, dígitos, hifens); `<storage-root>` é,
por exemplo, `D:\work` ou `/srv`. Compartilhe as duas pastas que ele
criou -- uma conta dedicada por compartilhamento, usando as senhas que o
`New-Lab` acabou de gerar no cofre do laboratório:

```powershell
# On the machine hosting the shares (elevated, Windows example)
New-LocalUser yuruna-pool  -Password (Read-Host -AsSecureString 'yuruna-pool password')
New-LocalUser yuruna-stash -Password (Read-Host -AsSecureString 'yuruna-stash password')
New-SmbShare -Name yuruna.pool  -Path D:\work\yuruna.pool  -FullAccess yuruna-pool
New-SmbShare -Name yuruna.stash -Path D:\work\yuruna.stash -FullAccess yuruna-stash
icacls D:\work\yuruna.pool  /grant 'yuruna-pool:(OI)(CI)M'
icacls D:\work\yuruna.stash /grant 'yuruna-stash:(OI)(CI)M'
```

Depois, em cada máquina que você configurar manualmente -- a máquina de
serviços compartilhados agora e a primeira máquina de ciclos em
[A.6](#a6-subir-a-primeira-máquina) -- preencha `networkStorage.*` em
`config/current/test.config.yml` e guarde as duas senhas de compartilhamento no
cofre do hospedeiro ([Definir as senhas SMB no cofre](../test-config.md#setting-the-smb-passwords-in-the-vault)).
Máquinas inscritas em [A.7](#a7-inscrever-cada-máquina-adicional)
recebem as duas coisas pela sincronização.

**Caminho guiado** -- `install/Invoke-YurunaSetup.ps1` executa o
`New-LocalLabStorage.ps1` no hospedeiro Syzygy quando você responde que o
armazenamento fica aqui. Para um NAS, crie primeiro os compartilhamentos
e as contas no NAS. O script configura e monta os compartilhamentos do
grupo e do stash que já existem. Tanto no modo interativo como no modo
não assistido, `storage.onFailure` decide se uma falha na montagem deve
parar o script (padrão `stop`) ou usar compartilhamentos locais
(`local` com `storage.localRoot`). Um laboratório não pode
recusar o armazenamento compartilhado: o serviço de stash e o
armazenamento de configuração do grupo precisam dele.

<a id="42383647-0005"></a>

<a id="a3-iniciar-o-serviço-caching-proxy-um-por-laboratório"></a>

### A.3 Iniciar o proxy de cache (um por laboratório)

Na máquina de serviços compartilhados; elevado no Windows, sem elevação
no macOS ([B.3](#42383647-000e)):

```
pwsh test/service/Start-CacheVM.ps1
```

Anote o IP da VM de cache que o script imprime -- o
`vmStart.cachingProxyIPAddress` de cada máquina
([A.6](#a6-subir-a-primeira-máquina)) aponta para ele.

O bloco "Lab token" do painel "Yuruna hosts dashboard" do Grafana mostra
o token do laboratório de seis caracteres usado para inscrever hospedeiros.
O token muda cerca de uma vez por minuto. Consulte-o sempre que executar
`Register-LabHost.ps1`.

**Caminho guiado** -- `install/Invoke-YurunaSetup.ps1` inicia esta VM, espera pelo
agregador do grupo e grava o `vmStart.cachingProxyIPAddress` **desta** máquina.
Todas as outras máquinas recebem o valor manualmente ou pela
sincronização.

<a id="42383647-0006"></a>

<a id="a4-iniciar-o-serviço-stash"></a>

### A.4 Iniciar o serviço de stash

Elevado no Windows, sem elevação no macOS; precisa da configuração de
A.2 nesta máquina ([B.4](#42383647-000f)):

```
pwsh test/service/Start-StashVM.ps1
```

**Caminho guiado** -- `install/Invoke-YurunaSetup.ps1` o inicia assim que o
armazenamento estiver configurado; caso contrário, lista o serviço de stash
como pulado.

<a id="42383647-0007"></a>

<a id="a5-iniciar-o-serviço-pool-control"></a>

### A.5 Iniciar o serviço de controle do grupo

Elevado no Windows, sem elevação no macOS
([B.5](#42383647-0010)):

```
pwsh test/service/Start-PoolControlVM.ps1
pwsh test/lab/Register-LabHost.ps1 -LabToken <code>
```

`<code>` é o valor atual do bloco "Lab token"
([A.3](#42383647-0005)); o
`Register-LabHost.ps1` inscreve este hospedeiro no laboratório.

**Caminho guiado** -- `install/Invoke-YurunaSetup.ps1` faz as duas linhas, lendo o
token rotativo de onde o bloco o lê, da fonte de dados Prometheus do
dashboard -- sem bloco para copiar -- e imprimindo um comando pronto para copiar e colar se não
conseguir. Ele também garante a existência do grupo Syzygy do laboratório e valida o
armazenamento de configuração; [pool-admin.md](../pool-admin.md) cobre a
administração manual. Ele não liga a inscrição automática
([B.5](#42383647-0010)).

<a id="42383647-0008"></a>

### A.6 Subir a primeira máquina

Na máquina que rodará ciclos primeiro: edite `config/current/test.config.yml` --
no mínimo `repositories.projectUrl` (e `GH_TOKEN` se for privado) e
`guestSequence`, mais os valores de `networkStorage.*` e as senhas de
compartilhamento de [A.2](#a2-criar-o-armazenamento-do-laboratório) e o
`vmStart.cachingProxyIPAddress` de
[A.3](#42383647-0005) -- depois
inscreva, valide e execute
([B.6](#b6-configurar-a-primeira-máquina)):

```
pwsh test/lab/Register-LabHost.ps1 -LabToken <code>
pwsh test/Test-RunnerConfig.ps1
pwsh test/Invoke-ProjectCycle.ps1
pwsh test/Start-TestRunner.ps1
```

Pule o `Register-LabHost.ps1` se esta for a máquina de serviços
compartilhados -- [A.5](#42383647-0007) já a
inscreveu. Corrija todo FAIL do `Test-RunnerConfig`; depure o
`Invoke-ProjectCycle` até ficar verde; depois deixe o executor ciclando
-- ele serve a página de status em `http://<host>:8080/`.

**Caminho guiado** -- no hospedeiro Syzygy, `install/Invoke-YurunaSetup.ps1` já criou
`config/current/test.config.yml`, definiu `repositories.projectUrl` (se
informado) e `vmStart.cachingProxyIPAddress` e executou esta etapa de
validação do `Test-RunnerConfig`; a inscrição de
[A.5](#42383647-0007) também semeia `pool.enabled`
e `pool.configurationRepositoryUrl`. `guestSequence` e `GH_TOKEN` nunca são tocados.
Ele não executa ciclos -- `Invoke-ProjectCycle.ps1` e
`Start-TestRunner.ps1` ficam com você.

<a id="42383647-0009"></a>

### A.7 Inscrever cada máquina adicional

> **Primeira vez, ou uma máquina que ainda precisa da conta de teste?**
> [Adicionando uma máquina a um laboratório](../lab-new-machine.md)
> percorre essa mesma sequência por completo -- criando a conta,
> entrando nela, a credencial do GitHub e o primeiro relatório do
> `Test-RunnerConfig.ps1`.

Em cada máquina restante ([B.7](#b7-cada-máquina-adicional)):

```
pwsh test/lab/Register-LabHost.ps1 -LabToken <code>
pwsh test/lab/Sync-HostConfiguration.ps1 -ReferenceHost <ip-or-name>
pwsh test/Invoke-ProjectCycle.ps1
```

A sincronização copia a configuração do hospedeiro de referência convertida
para este hospedeiro e termina executando o `Test-RunnerConfig.ps1`.

Se a máquina antes era um **hospedeiro autônomo**, execute
`pwsh test/pool/ConvertTo-PoolWorker.ps1 -ReferenceHost <ip-or-name>` no
lugar da sincronização. Ele faz a mesma sincronização e depois aposenta
os serviços locais que o laboratório agora fornece -- que, do
contrário, continuam vencendo a busca e servindo silenciosamente os
ciclos deste hospedeiro ([B.7](#b7-cada-máquina-adicional)).

Quando o `Invoke-ProjectCycle`
estiver verde, abra a interface do serviço de controle do grupo em
`http://<pool-control-service-vm-ip>/`, adicione o hospedeiro a um grupo na
página `/hosts`, defina a URL do framework e a URL do projeto desse grupo
na página `/pools` e então:

```
pwsh test/Start-TestRunner.ps1
```

**Caminho guiado** -- execute `pwsh install/Invoke-YurunaSetup.ps1` na máquina que vai
entrar no laboratório. Escolha **1** (Sim) na pergunta **Join an existing Syzygy lab?**
e informe a URL da página inicial do proxy de cache. O script descobre os
serviços do laboratório, inscreve o hospedeiro, configura os parâmetros do
grupo e o adiciona ao grupo Syzygy do laboratório se ele ainda não pertencer a
um grupo, ou a `default` em um laboratório configurado antes dos grupos Syzygy.
Sem nenhum dos dois, o hospedeiro fica sem grupo e o script emite um aviso. O
script pede confirmação antes de aposentar VMs de serviço ou desativar
compartilhamentos locais. Após a inscrição, o script oferece a opção de
ativar a automação de testes e depois executa `Test-RunnerConfig.ps1`.
Se a automação tiver sido ativada e o processo terminar sem falhas nem
pendências, o script deixa o prompt em `test/` e exibe
`pwsh -NoProfile -File ./Start-RunnerConsole.ps1`.

---

<a id="42383647-000a"></a>

## Seção B: Aprofundamento

<a id="42383647-000b"></a>

<a id="b0-o-script-de-configuração-guiada-em-um-beacon"></a>

### B.0 Configuração guiada em um hospedeiro Syzygy

Referência para o atalho no topo deste guia. No modo laboratório, o
`install/Invoke-YurunaSetup.ps1` cobre, somente no hospedeiro Syzygy: as configurações do hospedeiro
([A.1](#a1-habilitar-a-automação-de-testes-todas-as-máquinas)), o
armazenamento ([A.2](#a2-criar-o-armazenamento-do-laboratório)), o
proxy de cache ([A.3](#42383647-0005)), o serviço de stash
([A.4](#42383647-0006)) e o serviço de controle do grupo
([A.5](#42383647-0007)), a inscrição do próprio
hospedeiro -- lendo o token rotativo da fonte de dados Prometheus do
dashboard no proxy (`<proxy-ip>:3000`) -- e o trabalho
com `test.config.yml` e a etapa de validação de
[A.6](#a6-subir-a-primeira-máquina), além de garantir a existência do
grupo Syzygy do laboratório. As configurações do hospedeiro são puladas se a máquina só hospeda
serviços. O serviço de stash requer armazenamento. Para um NAS existente,
o script grava os dados dos compartilhamentos do grupo e do stash, cria
os pontos de montagem locais e monta os compartilhamentos. No Ubuntu,
primeiro instala a regra de sudoers para `sudo -n`.

Use o bootstrapper do sistema operacional para instalar os requisitos e
clonar o projeto. Crie os compartilhamentos e as contas no NAS. Execute
a varredura de inscrição automática
([B.5](#42383647-0010)) e inicie os ciclos.
Você ainda precisa concluir [A.6](#a6-subir-a-primeira-máquina).

A subida adota uma VM de serviço saudável e substitui uma que esteja
não saudável, parcialmente removida ou ausente. `-Rebuild` substitui
todas as VMs de serviço da execução; reserve cerca de 15 minutos para o
proxy.

Uma execução interativa grava as respostas que ela *resolveu* em
`config/current/setup.answers.lab.yml`; devolva esse arquivo com `-AnswerFile`
para montar o próximo hospedeiro Syzygy do mesmo jeito. A única chave de
laboratório é `lab.name`, acima do conjunto autônomo. O grupo do Syzygy
não é uma escolha. Ele se chama `syzygy-<host platform>-N`, como em
`syzygy-macos-159`, em que `N` é o sufixo dos nomes das VMs de serviço. Toda
execução o cria no armazenamento de configuração quando ele não existe e
deixa intacto um existente. Um grupo `default` de um laboratório mais antigo
permanece ao lado dele. `test/lab/Start-Syzygy.ps1` cria o mesmo grupo. O
serviço de controle do grupo informa aos novos hospedeiros em qual grupo
devem entrar.

Uma execução não assistida com `storage.kind: local` também precisa de
`storage.localRoot`, e é recusada no primeiro segundo sem ele -- o
`New-LocalLabStorage.ps1` roda como processo filho com o stdin fechado,
então não há como perguntar. Uma execução interativa também não
pergunta: ela adota a convenção da plataforma e registra isso no log da
execução. Em um hospedeiro Syzygy, uma falha de armazenamento encerra a execução,
porque o armazenamento de configuração do grupo e o serviço de stash ficam
nele.

Parâmetros, semântica de reexecução e o que faz uma execução falhar são
compartilhados com o caminho autônomo:
[operator.md B.0](../operator.md#b0-the-guided-setup-script). Para
devolver uma máquina ao estado anterior, veja
[test/lab/Disable-TestAutomation.ps1](../../test/lab/Disable-TestAutomation.ps1)
([B.1](#b1-habilitar-a-automação-de-testes-todas-as-máquinas)).

<a id="42383647-000c"></a>

### B.1 Habilitar a automação de testes (todas as máquinas)

```
pwsh test/lab/Enable-TestAutomation.ps1
```

Execute em cada máquina do laboratório. Adesão explícita que a
transforma em um hospedeiro de teste: suspensão do monitor, protetor de tela,
bloqueio de tela, escala de exibição (Windows), concessões de TCC
(macOS). Administrador no Windows; sem elevação no macOS e no Ubuntu --
sob `sudo`, seus módulos do PowerShell vão parar no perfil do root.
Idempotente; suporta `-WhatIf`. No Windows, saia e entre novamente na
sessão se ele relatar mudanças de escala de exibição -- o OCR precisa
de escala de 100%. Detalhes:
`host/<platform>/Enable-TestAutomation.ps1`.

**Devolver uma máquina ao estado anterior** --
`pwsh test/lab/Disable-TestAutomation.ps1` é o inverso; detalhamento
completo: [operator.md](../operator.md#putting-the-machine-back). Em uma
máquina de laboratório, `-StopServices` também para as VMs
de cache, de stash e de controle do grupo -- na máquina de serviços
compartilhados isso derruba o laboratório inteiro, e é por isso que ele
vem desligado por padrão.

Duas observações específicas do laboratório: ele **se recusa a rodar
enquanto um executor de testes é dono do diretório de runtime** -- o
estado normal de um hospedeiro de laboratório em ciclo, então pare o executor
primeiro -- e ele nada sabe sobre **inscrição**: as chaves `pool.*` e a
chave de autenticação interna ficam onde estão. Para sair de um grupo,
use os comandos de administração de grupo
([pool-admin.md](../pool-admin.md)); para tirar um hospedeiro do painel, use
`test/pool/Remove-PoolHost.ps1`.

<a id="42383647-000d"></a>

<a id="b2-armazenamento-do-laboratório-compartilhamentos-pool-e-stash-idealmente-em-um-nas"></a>

### B.2 Armazenamento do laboratório: compartilhamentos do grupo e do stash (idealmente em um NAS)

O armazenamento do grupo e do stash ([pool-storage.md](../pool-storage.md),
[stash-guide.md](../stash-guide.md)) usa compartilhamentos SMB3 separados,
`yuruna.pool` e `yuruna.stash`, em um NAS ou na máquina que hospeda os
serviços compartilhados. O `test/lab/New-Lab.ps1` cria as pastas, as
configurações e o cofre do laboratório e inicializa o repositório de
configuração do grupo em uma etapa idempotente. Veja os comandos em
[A.2](#a2-criar-o-armazenamento-do-laboratório).

`config/current/lab.<lab-name>.yml` registra o nome do laboratório, a data
de criação, os caminhos do grupo e do stash e o caminho do repositório de
configuração do grupo. O arquivo correspondente
`vault/current/lab.<lab-name>.vault.yml` guarda o nome do laboratório e
as credenciais dos compartilhamentos. Os dois documentos YAML usam a
versão 3 do esquema.

Ao definir o armazenamento, `Start-Syzygy.ps1` pede um `LabFolder` relativo
e a pasta pai separadamente. Os padrões são `syzygy/macos`,
`syzygy/windows` e `syzygy/ubuntu`. Com `//ypool-nas/work` como pasta pai
no NAS, o padrão do macOS coloca o pool em `//ypool-nas/work/syzygy/macos/yuruna.pool`.
O stash usa `yuruna.stash` no mesmo `LabFolder`, sob a pasta pai escolhida
para ele. No armazenamento local, `yuruna.images` é um terceiro
compartilhamento SMB ao lado de `yuruna.pool` e `yuruna.stash`, dentro de
`LabFolder`. Ele usa a conta separada `yuruna-images` e segue as mesmas regras
de propriedade e confirmação de exclusão.
O diretório local padrão desses compartilhamentos é
`host-data/lab-storage` dentro do checkout.

Ao definir o armazenamento em NAS, o Start-Syzygy coleta os dados dos compartilhamentos
do pool, do stash e de imagens, nessa ordem, antes de montar qualquer um deles.
Os padrões para imagens são `//yimages-nas/work` e `yuruna-images`. Escolha a
raiz do compartilhamento. O Syzygy cria `yuruna.images` diretamente nela e
verifica o acesso. Vários laboratórios podem usar essa pasta. A primeira
inicialização após a atualização precisa das configurações de imagens.
Um diretório recém-criado começa vazio. Os laboratórios que selecionam um
diretório existente podem reutilizar as imagens armazenadas. Planeje a
reinicialização dos Syzygies participantes em conjunto. `Remove-Syzygy.ps1`
informa o local da pasta
compartilhada de imagens e a mantém. Para excluir a pasta manualmente no NAS
ou via SMB, primeiro interrompa a gravação de imagens em todos os
laboratórios que a compartilham.

Escolha outro `LabFolder` para um laboratório da mesma plataforma de hospedeiro
ou aceite compartilhar o armazenamento existente. Escolha **1** (Sim) na
pergunta sobre continuar com as configurações atuais para manter os
caminhos de um laboratório configurado. Escolha **2** (Não) para redefinir o
armazenamento. Um armazenamento sem `LabFolder` não é mantido: o
Start-Syzygy pede um `LabFolder` como faz para um armazenamento novo e
oferece as pastas anteriores como origem de cópia. O `Update-Syzygy.ps1`
pede o `LabFolder` na revisão das configurações, antes de aguardar um commit.
Um início que não pode perguntar, como um início autônomo do
`Update-Syzygy.ps1` cuja revisão não registrou um `LabFolder`, é
interrompido. Se um destino mudar, o Syzygy verifica
separadamente as pastas anteriores do grupo e do stash. Se encontrar uma
pasta, pergunta se você quer copiar os dados. Escolha **2** (Não, a opção
padrão) para pular a cópia. Se a pasta anterior não existir, a configuração
prossegue com a pasta escolhida e a cria se necessário. Deixe as gravações
no armazenamento anterior terminarem antes de iniciar uma cópia para que
ela capture um conjunto consistente de arquivos. A cópia preserva os dados
de origem. O Syzygy recria as VMs de serviço para usar o armazenamento
escolhido.

Ele gera uma credencial por conta de compartilhamento no cofre do
laboratório -- YAML puro protegido por permissões de sistema de
arquivos, de modo que ele continua **copiável para as outras máquinas
do laboratório** (arquivos presos ao DPAPI não seriam
descriptografados em outro lugar; veja
`test/schemas/lab.vault.schema.yml`). Compartilhar as pastas é tarefa
sua -- uma conta dedicada por compartilhamento, como no exemplo de A.2;
qualquer servidor Samba/SMB com os mesmos nomes de compartilhamento e
contas funciona. Depois, em cada máquina, preencha `networkStorage.*`,
ponha as senhas de compartilhamento no cofre e defina
`networkStorage.moveLogsToPoolStorage:
true` nos hospedeiros que devem arquivar ciclos
([test-config.md](../test-config.md)).

**Quando o armazenamento fica na máquina em que você está, o
`test/lab/New-LocalLabStorage.ps1` faz a etapa inteira no lugar** -- as
contas, o servidor SMB, os compartilhamentos, as entradas do cofre, as
montagens e as seis chaves `networkStorage.*`, além da chamada a
`New-Lab`. Idempotente, aceita `-WhatIf`, e `-MoveLogs` para
`networkStorage.moveLogsToPoolStorage`. Detalhes:
[operator.md B.7](../operator.md#b7-local-shares-for-pool-and-stash-storage).

Os compartilhamentos são consumidos por aliases do arquivo hosts
(`ypool-nas`, `ystash-nas`) que resolvem para loopback, de modo que um
laboratório de uma máquina só exercita o mesmo código de montagem e
replicação que um com NAS
([operator.md B.7](../operator.md#b7-local-shares-for-pool-and-stash-storage)).

Uma máquina **autônoma** ganha mais um alias, `yuruna-dash`, apontando
para a VM de cache em vez do loopback: ele torna o painel
"Yuruna hosts dashboard" `http://yuruna-dash:3000/d/yuruna-pool/yuruna-hosts`, uma
URL que vale a pena guardar nos favoritos porque sobrevive à
recriação da VM de cache com uma nova concessão DHCP. O `Invoke-YurunaSetup.ps1` o
reescreve a cada execução a partir do mesmo endereço que grava em
`vmStart.cachingProxyIPAddress`. Um laboratório não ganha esse alias -- seu
proxy é compartilhado, e todas as outras máquinas chegam a ele por essa
chave de configuração.

O alias é **local do hospedeiro de propósito** -- as VMs de serviço não o
usam. Dentro de um convidado, `127.0.0.1` é o loopback do próprio
convidado (a montagem falha com `cifs_mount ... -111`), então cada
criação de uma VM grava o endereço em que este hospedeiro é alcançável a
partir da rede daquela VM: o endereço de LAN para uma VM em bridge, o
gateway do hipervisor para uma com NAT. Duas consequências: o endereço
é fixado no momento da **criação da VM**, então um hospedeiro que muda de
endereço (ou alterna entre Wi-Fi e Ethernet) precisa que as VMs de
serviço sejam recriadas. A porta TCP 445 de entrada precisa estar
alcançável a partir da rede da VM para que um convidado em bridge
consiga montar.

**Adicionar mais laboratórios àquela máquina** exige apenas o `New-Lab`:
as contas de compartilhamento valem para a máquina inteira, então ele
reaproveita a raiz e as credenciais já presentes em vez de cunhar um
segundo conjunto -- veja
[operator.md B.7](../operator.md#b7-local-shares-for-pool-and-stash-storage).

**Ele serve apenas para armazenamento local.** Um NAS é dono das
próprias contas -- crie-as no dispositivo e depois aponte
`networkStorage.*` para ele, como acima.

<a id="42383647-000e"></a>

<a id="b3-iniciar-o-serviço-caching-proxy--painéis"></a>

### B.3 Iniciar o proxy de cache + painéis

```
pwsh test/service/Start-CacheVM.ps1
```

Um proxy serve o laboratório inteiro. O script cria a VM
`yuruna-caching-proxy-service` e expõe as portas 80 (certificado da CA),
3128/3129 (Squid), 3000 (Grafana), 9302 (acompanhamento ao vivo do parser). Elevado no
Windows; sem elevação no macOS. Em cada máquina do laboratório, defina
`vmStart.cachingProxyIPAddress` com o IP deste proxy. A criação da VM gera uma
chave de autenticação interna no cofre deste hospedeiro quando não existe
nenhuma, e o painel "Yuruna hosts dashboard" do Grafana mostra o "Lab token"
rotativo de 6 caracteres que as etapas seguintes resgatam para
inscrever hospedeiros. A VM de cache sobrevive a reinstalações do framework.
Detalhes:
[caching.md](../caching.md#42f6b05f-003c).

<a id="42383647-000f"></a>

<a id="b4-iniciar-o-serviço-stash"></a>

### B.4 Iniciar o serviço de stash

```
pwsh test/service/Start-StashVM.ps1
```

Sobe a VM `yuruna-stash-service` -- a caixa de depósito de todo o
laboratório para arquivos e trechos (interface web + scp). Elevado no
Windows, sem elevação no macOS. Ela monta o compartilhamento
`yuruna.stash` de
[B.2](#b2-armazenamento-do-laboratório-compartilhamentos-pool-e-stash-idealmente-em-um-nas),
então configure isso primeiro. Sem login; apenas redes confiáveis. Guia
do usuário: [stash-guide.md](../stash-guide.md).

No macOS, `pwsh test/lab/Start-Syzygy.ps1` usa o modo Bridged por padrão nas
quatro VMs de serviço para que cada uma obtenha seu próprio endereço na
LAN via DHCP. Verifique esses endereços de outra máquina na LAN, inclusive
a interface web do stash na porta 80 e o SCP na porta 22. Use
`-UtmNetworkMode Shared` em uma rede Wi-Fi que não comporte tráfego de
convidados em bridge. Se você omitir `-UtmNetworkMode`, o valor `Bridged`
ou `Shared` já definido em `YURUNA_UTM_SERVICE_NETWORK_MODE` será usado.

Quando nenhum modo é definido, os scripts que iniciam serviços do UTM
individualmente usam Shared NAT no Wi-Fi e Bridged na Ethernet, inclusive
em adaptadores Ethernet USB. No modo Shared NAT, os pares usam
`<host-lan-ip>:2222` para SSH e SCP no stash.

<a id="42383647-0010"></a>

<a id="b5-iniciar-o-serviço-pool-control"></a>

### B.5 Iniciar o serviço de controle do grupo

```
pwsh test/service/Start-PoolControlVM.ps1
```

Sobe a VM `yuruna-pool-control-service` -- interface do operador + API
para a configuração do grupo: criar grupos, adicionar hospedeiros, definir
os repositórios de cada grupo. Elevado no Windows, sem elevação no macOS. Com
UTM Shared NAT ([B.4](#42383647-000f)), o hospedeiro encaminha o
serviço e os pares abrem
`http://<host-lan-ip>:8091/` (os encaminhamentos por serviço nunca
mudam: proxy de cache `:80`, serviço de stash `:2222`, serviço de controle do grupo `:8091`,
agente de download `:8082`). O cloud-init compila o daemon dentro do
convidado (sem precisar de `go` no hospedeiro) e persiste seu log de
auditoria + status em `poolStorageNetworkPath` -- configure os
compartilhamentos
([B.2](#b2-armazenamento-do-laboratório-compartilhamentos-pool-e-stash-idealmente-em-um-nas))
primeiro. A interface está na porta 80
(`http://<pool-control-service-vm-ip>/`), também linkada na tabela
Extension hosts do painel "Yuruna hosts dashboard" do Grafana. Inscreva este hospedeiro
com `test/lab/Register-LabHost.ps1 -LabToken <code>` (o valor do bloco "Lab
token"); o script busca a chave de autenticação interna compartilhada e
a coloca no cofre do hospedeiro. O `install/Invoke-YurunaSetup.ps1` faz isso para o hospedeiro Syzygy
-- mas **a inscrição automática continua desligada** até que um bloco
`autoEnrollment` nomeie um grupo de destino no `pools.yml` do
armazenamento de configuração *e* o daemon rode com `--auto-enroll`; até
lá, um hospedeiro inscrito não entra em nenhum grupo por conta própria.
Adicione `-HostSideProof` para rodá-lo diretamente neste hospedeiro
(interface em `http://<host>:8090/`, precisa de `go` + `pwsh`).
Detalhes: [Serviço de controle do grupo](../pool-admin.md#pool-control-service).

Cada VM de serviço tem a própria conta de administrador e chave de cofre
-- veja
[Contas de administrador das VMs](../operator.md#vm-administrator-accounts).

<a id="42383647-0011"></a>

### B.6 Configurar a primeira máquina

Na máquina que rodará ciclos primeiro (qualquer uma delas):

1. **Inscreva-se no laboratório** -- `pwsh test/lab/Register-LabHost.ps1
   -LabToken <code>` (valor atual do bloco "Lab token"); já feito para
   a máquina de serviços compartilhados em
   [B.5](#42383647-0010). Sem o token, o hospedeiro ainda
   cicla de forma autônoma, mas nunca reporta aos painéis do
   laboratório.
2. **Configure e valide** -- edite `config/current/test.config.yml` e execute
   `pwsh test/Test-RunnerConfig.ps1`
   ([guia do operador B.6](../operator.md#b6-configure-and-validate));
   inclua os valores de `networkStorage.*` e as senhas de
   compartilhamento de
   [B.2](#b2-armazenamento-do-laboratório-compartilhamentos-pool-e-stash-idealmente-em-um-nas)
   e o `vmStart.cachingProxyIPAddress` de
   [B.3](#42383647-000e).
3. **Um ciclo local** -- `pwsh test/Invoke-ProjectCycle.ps1` até ficar
   verde; um ciclo sem laço em volta é o lugar mais barato para depurar.
4. **Ciclos contínuos** -- `pwsh test/Start-TestRunner.ps1`; ele inicia
   automaticamente a página de status em `http://<host>:8080/`
   ([runner-outer-loop.md](../runner-outer-loop.md)).

<a id="42383647-0012"></a>

### B.7 Cada máquina adicional

Passo a passo, com as partes humanas (conta de teste, entrada na sessão,
credencial do GitHub, leitura do primeiro relatório de validação):
[Adicionando uma máquina a um laboratório](../lab-new-machine.md).

1. **Linha de base do SO, verificação prévia, instalação, usuário de
   teste** -- guia do operador até
   [A.2](../operator.md#a2-create-the-test-user); reinicie se o instalador
   pedir.
2. **Habilite a automação de testes** --
   `pwsh test/lab/Enable-TestAutomation.ps1`
   ([B.1](#b1-habilitar-a-automação-de-testes-todas-as-máquinas)).
3. **Inscreva-se no laboratório e depois sincronize a configuração de
   um hospedeiro existente:**

   ```
   pwsh test/lab/Register-LabHost.ps1 -LabToken <code>
   pwsh test/lab/Sync-HostConfiguration.ps1 -ReferenceHost <ip-or-name>
   ```

   O `Register-LabHost.ps1` resgata no agregador o código do bloco "Lab
   token" e guarda a chave de autenticação interna no cofre deste
   hospedeiro. A sincronização então copia o `test.config.yml` do hospedeiro de
   referência convertido para este hospedeiro (caminhos de
   compartilhamento, pontos de montagem, aliases de hospedeiro) e **termina
   executando o Test-RunnerConfig.ps1**. Se o agregador estiver
   inacessível, pule o `Register-LabHost.ps1` e passe a chave bruta (do
   cofre do hospedeiro de serviços compartilhados) para a sincronização:
   `-InternalAuthenticationKey '<raw-key>' -SaveInternalAuthenticationKey`. Nenhum
   proxy de cache local é necessário -- o
   `vmStart.cachingProxyIPAddress` sincronizado aponta para o compartilhado.

   Antes de sobrescrever qualquer coisa, a sincronização compara a
   configuração obtida com o `test.config.yml.template` deste hospedeiro e
   interrompe para perguntar se o hospedeiro de referência está atrasado em
   relação a ele -- listando chaves aposentadas que ele ainda usa,
   chaves atuais que lhe faltam e chaves que o schema descartou.
   Corrija na origem (`pwsh tools/Convert-RunnerConfig.ps1` +
   `Test-RunnerConfig.ps1` lá) e sincronize de novo. `-AllowStaleReference`
   aceita a divergência; sob `-NonInteractive`, uma referência
   desatualizada faz a execução falhar sem ele, de modo que uma
   sincronização não assistida não consegue propagar uma configuração
   migrada pela metade.
   **Uma máquina que era um hospedeiro autônomo precisa da conversão, não
   da sincronização.** O `Sync-HostConfiguration.ps1` substitui a
   configuração; ele não aposenta aquilo para onde a configuração
   antiga apontava, e uma VM de serviço local remanescente *vence*.
   As áreas de extensão são resolvidas como fixação do operador ->
   **uma VM neste hospedeiro** -> o registro do grupo, então uma máquina que
   mantém o próprio serviço de stash continua usando-o e nunca consulta o
   do laboratório -- e os ciclos dela passam enquanto isso. Parar a VM
   também não basta: a varredura de cada ciclo reinicia toda VM de
   serviço registrada mas parada. Use:

   ```
   pwsh test/lab/Register-LabHost.ps1 -LabToken <code>
   pwsh test/pool/ConvertTo-PoolWorker.ps1 -ReferenceHost <ip-or-name>
   ```

   Ele executa a sincronização acima e depois aposenta todas as VMs de
   serviço locais (proxy de cache, serviço de stash, serviço de controle do grupo,
   agente de download) pelo `Stop-*VM.ps1` de cada serviço -- que
   também limpa o marcador de extensão e atualiza o
   `host.registration.json`, de modo que o hospedeiro sai da linha Extension hosts do painel dentro de uma sondagem do agregador --, remove os
   aliases do arquivo hosts que aqueles serviços possuíam e verifica o
   estado final. `-KeepCachingProxy` mantém um Squid local aquecido em
   um link lento. Adicione `-WhatIf` para pré-visualizar; isso não
   exige elevação.

   A chave de autenticação interna é **obrigatória** para a conversão.
   Sem ela, as entradas de cofre que esta máquina cunhou para os
   compartilhamentos que ela mesma servia sobreviveriam, e o
   armazenamento do laboratório nunca viu essas senhas -- a montagem
   falha mais tarde com um erro de credencial que ninguém liga a esta
   etapa.

   O armazenamento é relatado, nunca excluído:
   `pwsh test/lab/Clear-LocalLabStorage.ps1` retira os
   compartilhamentos SMB, as contas `yuruna-pool` / `yuruna-stash` e
   as isenções de loopback, depois imprime os tamanhos sob a raiz do
   armazenamento e o comando exato para recuperá-los. Comece com
   `-ReportOnly`.
4. **(Recomendado) um ciclo local** -- `pwsh test/Invoke-ProjectCycle.ps1`
   para provar que o hospedeiro está verde de forma autônoma antes de o grupo
   comandá-lo.
5. **Entre em um grupo e receba atribuições** -- abra a interface do
   serviço de controle do grupo em `http://<pool-control-service-vm-ip>/`
   (linkada como "Serviço de controle do grupo" na tabela Extension hosts do
   painel "Yuruna hosts dashboard" do Grafana), adicione este hospedeiro a um grupo
   na página `/hosts` e defina a URL do framework e a URL do projeto
   desse grupo na página `/pools`. Equivalente na CLI:
   `test/pool/Add-PoolMembership.ps1` + `test/pool/Set-PoolRepository.ps1`
   ([pool-admin.md](../pool-admin.md)). Depois inicie
   `pwsh test/Start-TestRunner.ps1`.

---

<a id="42383647-0013"></a>

## Solução de problemas na subida

Sintomas específicos deste runbook. Problemas de montagem de
armazenamento em geral estão em
[pool-storage.md](../pool-storage.md#operating--troubleshooting).

**O `New-LocalLabStorage.ps1` para em `[5/8]` com um erro de saída 131
que menciona o .NET ou o `libhostfxr` (macOS).** A etapa se relança sob
`sudo` para gravar `/etc/hosts`, e um PowerShell do Homebrew não
consegue iniciar sem o `DOTNET_ROOT` que seu wrapper define. Registre a
localização do runtime uma vez e execute de novo -- o script retoma de
onde parou:

```
echo "$(brew --prefix dotnet)/libexec" | sudo tee /etc/dotnet/install_location_$(uname -m)
```

As instalações atuais gravam esse arquivo para você; só hospedeiros mais
antigos precisam disso.

**As montagens SMB falham em `[8/8]` com um erro de autenticação, e
a senha está correta (macOS).** O `smbd` aceita apenas a credencial
SMB-NT, que o `sysadminctl` não cria; as versões atuais a habilitam e a
comprovam. Para reparar uma conta criada antes, por conta:

```
sudo pwpolicy -u yuruna-pool -sethashtypes SMB-NT on
sudo sysadminctl -resetPasswordFor yuruna-pool -newPassword '<the lab-vault password>'
```

O tipo de hash só afeta senhas definidas *depois*, então a redefinição é
obrigatória. A senha está em
`vault/current/lab.<lab-name>.vault.yml`.

**Um script de VM de serviço relata sucesso, mas a VM não está rodando,
ou culpa o cloud-init / a compilação do daemon / o NAS por uma VM que
nunca inicializou.** Os três scripts verificam que a VM atingiu
`running` antes de qualquer coisa a jusante e falham nomeando o estado
que observaram, então esse sintoma significa que os scripts estão
desatualizados.

**Uma VM de serviço relata que o compartilhamento do grupo ou do stash
não está disponível.** O hospedeiro que cria a VM resolve para ela o
nome do servidor NAS, e um nome que existe apenas no arquivo hosts de
outra máquina não é resolvido em lugar nenhum numa máquina nova.
`Start-Syzygy.ps1` e `install/Invoke-YurunaSetup.ps1` pedem o endereço de um nome
assim; para adicioná-lo à mão, execute a partir de um shell elevado
`pwsh automation/Set-HostAlias.ps1 -Hostname ypool-nas -IPAddress <NAS address>`.
Em uma VM criada a partir dos seeds atuais, a renovação da credencial
do NAS, a cada 30 minutos, então monta o compartilhamento e executa de
novo a inicialização da VM. Uma VM mais antiga precisa ser recriada.

**A configuração do worker informa que o proxy de cache não alcança o
serviço Syzygy.** Um hospedeiro que entra no laboratório encontra o Syzygy
pelo agregador do grupo no proxy de cache, que consulta o serviço Syzygy da
máquina que criou a VM de cache (`syzygyService.port`, 8081 por padrão).
Execute `pwsh test/lab/Start-Syzygy.ps1` nessa máquina; ele inicia o
serviço Syzygy e abre a porta no firewall com a regra
`Yuruna: Allow inbound TCP :8081 (Syzygy service)`. As VMs de serviço de
uma versão anterior ainda procuram o serviço do hospedeiro na porta
8080. Recrie essas VMs com o mesmo comando.

O agregador lê o serviço Syzygy uma vez por consulta, a cada 30 segundos por
padrão, então um laboratório criado há poucos instantes, ou uma leitura
que esgotou o tempo, parece não confirmado até uma consulta seguinte. A
configuração espera até 90 segundos que o agregador confirme o serviço antes
de falhar, e a mensagem cita o motivo que ele ainda informa: a VM do caching
proxy não tem endereço do serviço Syzygy (recrie-a com
`Start-Syzygy.ps1`), a última leitura do endereço falhou, com o erro do
agregador, ou o endereço responde como outra máquina.
`Start-Syzygy.ps1` executa a mesma descoberta no Syzygy antes de mostrar o
endereço do painel do laboratório, então um endereço que ele imprimiu podia
ser descoberto naquele momento.

**Um hospedeiro que entra no laboratório avisa que o Syzygy não tem uma
chave de assinatura do espelho Git registrada.** O hospedeiro entra sem
chave, e as leituras do seu espelho Git ficam sem verificação.
`Start-Syzygy.ps1` registra a chave do seu proxy de cache no seu próprio
`config/current/test.config.yml` depois que o proxy inicia; execute-o no Syzygy e
depois entre de novo. Uma chave que falha na validação nunca é copiada.

**A VM de controle do grupo nunca monta o compartilhamento do grupo --
`cifs_mount failed w/return code = -111`.** O nome de servidor do
compartilhamento foi resolvido para algo local do hospedeiro (`mount error(13)`
indica uma credencial rejeitada, como descrito acima). Na versão atual, a
criação da VM grava no seed um endereço alcançável a partir do convidado.
Uma VM mais antiga precisa ser recriada. Confirme de dentro do
convidado:

```
getent hosts ypool-nas          # what the guest resolves, if anything
grep cifs /etc/fstab            # the ip= option should name the host
```

**O bundle ou os artefatos pertencem ao root e o UTM não abre a VM
(macOS).** Alguma coisa foi executada com `sudo`. Veja a observação no
topo da [Seção A](#seção-a-início-rápido) para identificar os diretórios
afetados, e execute de novo sem elevação.

---

<a id="42383647-0014"></a>

<a id="dois-pools-executando-dois-conjuntos-de-testes-diferentes"></a>

## Dois grupos executando dois projetos diferentes

Um exemplo prático: um laboratório, dois grupos de hospedeiros, cada um
executando um corpo diferente de testes. Os nomes são apenas exemplos.

Suponha quatro hospedeiros registrados e verdes de forma autônoma
([B.7](#b7-cada-máquina-adicional)), o NAS do grupo
([B.2](#b2-armazenamento-do-laboratório-compartilhamentos-pool-e-stash-idealmente-em-um-nas))
e a VM do serviço de controle do grupo
([B.5](#42383647-0010)). `<configuration-url>` é a URL git
gravável da configuração do grupo; todo comando que altera a configuração a
recebe.

<a id="42383647-0015"></a>

### 1. Escolher os repositórios de framework e de projeto de cada grupo

Cada grupo executa um **par** de repositórios de framework e de
projeto: um membro em grupo substitui as URLs de `repositories.*` pelo
par do grupo durante o ciclo e executa o plano `test.runner.yml` desse
projeto. Dois corpos de testes, portanto, significam dois
repositórios de projeto -- ou dois branches ou forks de um só. O
`GH_TOKEN` nunca é guardado na configuração do grupo; ele permanece local ao
hospedeiro. Nada é registrado de antemão: o passo 4 define cada par
diretamente no seu grupo.

<a id="42383647-0016"></a>

<a id="2-criar-os-dois-pools"></a>

### 2. Criar os dois grupos

```powershell
pwsh test/pool/New-Pool.ps1 -PoolID poola -DisplayName 'Pool A' -ConfigurationGitUrl <configuration-url>
pwsh test/pool/New-Pool.ps1 -PoolID poolb -DisplayName 'Pool B' -ConfigurationGitUrl <configuration-url>
```

`-PoolID` é permanente: o `New-Pool.ps1` gera um `poolGuid` estável
para ele, então renomear depois significa um
grupo novo e bifurca o histórico de telemetria.

<a id="42383647-0017"></a>

### 3. Dividir os hospedeiros entre eles

Um hospedeiro pertence a **no máximo um grupo**, e é isso que torna a divisão
significativa. Cada `-HostID` é o `runtime/host.uuid` daquele hospedeiro:

```powershell
pwsh test/pool/Add-PoolMembership.ps1 -PoolID poola -HostID <host-1-uuid> -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Add-PoolMembership.ps1 -PoolID poola -HostID <host-2-uuid> -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Add-PoolMembership.ps1 -PoolID poolb -HostID <host-3-uuid> -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Add-PoolMembership.ps1 -PoolID poolb -HostID <host-4-uuid> -ConfigurationGitUrl <configuration-url>
```

<a id="42383647-0018"></a>

<a id="4-atribuir-um-conjunto-de-testes-a-cada-pool"></a>

### 4. Definir as URLs de framework e de projeto de cada grupo

```powershell
pwsh test/pool/Set-PoolRepository.ps1 -PoolID poola -FrameworkUrl <framework-url> -ProjectUrl <project-a-url> -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Set-PoolRepository.ps1 -PoolID poolb -FrameworkUrl <framework-url> -ProjectUrl <project-b-url> -ConfigurationGitUrl <configuration-url>
```

Na interface do serviço de controle do grupo, digite as mesmas duas URLs nas duas caixas
de cada grupo na página `/pools` -- a URL do framework na caixa de cima,
a URL do projeto na de baixo -- e salve. Um grupo contém exatamente um
par; defini-lo substitui o anterior. Os membros não dividem o trabalho:
cada membro de `poola` clona `<project-a-url>` e executa o plano completo
dele, reportando sob o grupo.

<a id="42383647-0019"></a>

### 5. Verificar antes do próximo ciclo

```powershell
pwsh test/pool/Test-PoolConfiguration.ps1 -ConfigurationGitUrl <configuration-url>          # schema-validates the configuration files
pwsh test/pool/Get-PoolStatus.ps1  -PoolID poola -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Get-PoolStatus.ps1  -PoolID poolb -ConfigurationGitUrl <configuration-url>
```

O `Test-PoolConfiguration.ps1` também impõe a regra de um grupo por hospedeiro; o
`Get-PoolStatus.ps1` mostra os membros, o `configuredState` e as URLs de
framework e de projeto do grupo. Nenhum dos dois sonda as URLs dos repositórios -- um
erro de digitação só aparece quando o próximo ciclo de um membro clona.
Cada executor puxa a configuração no início do ciclo, então uma mudança
entra em vigor no ciclo seguinte, sem reiniciar nada.

<a id="42383647-001a"></a>

<a id="6-operar-os-dois-pools-de-forma-independente"></a>

### 6. Operar os dois grupos de forma independente

`configuredState` é por grupo, então um pode ficar pausado enquanto o outro
continua ciclando:

```powershell
pwsh test/pool/Set-PoolConfiguredState.ps1 -PoolID poolb -State paused -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Set-PoolConfiguredState.ps1 -PoolID poolb -State run    -ConfigurationGitUrl <configuration-url>
```

Para mover um hospedeiro do Pool A para o Pool B, drene-o primeiro, deixe o
ciclo atual terminar, depois remova e adicione de novo:

```powershell
pwsh test/pool/Set-PoolConfiguredState.ps1  -PoolID poola -State drain  -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Remove-PoolMembership.ps1   -PoolID poola -HostID <host-2-uuid> -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Add-PoolMembership.ps1        -PoolID poolb -HostID <host-2-uuid> -ConfigurationGitUrl <configuration-url>
pwsh test/pool/Set-PoolConfiguredState.ps1  -PoolID poola -State run    -ConfigurationGitUrl <configuration-url>
```

A drenagem interrompe o processo do executor em todos os membros do Pool A; então,
reinicie o `Start-TestRunner.ps1` nos hospedeiros que ficaram -- e no hospedeiro
movido depois que ele estiver no Pool B. Referência completa de
comandos e limitações: [pool-admin.md](../pool-admin.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Última revisão: 2026.12.14

Voltar para [Yuruna](../../README.md)
