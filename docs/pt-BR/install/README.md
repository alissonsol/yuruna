<a id="420f54a5-0001"></a>

<a id="scripts-de-instalação"></a>

# Scripts de instalação no hospedeiro

Um instalador inicial por hospedeiro. Cada um é idempotente, solicita
elevação uma única vez com um aviso antecipado e clona o repositório em
`~/git/yuruna` (ou `%USERPROFILE%\git\yuruna` no Windows).

Por padrão, o clone acompanha o branch `main`, de modo que o hospedeiro
**atualiza automaticamente o framework a cada ciclo**. Para
congelar um hospedeiro em uma versão fixa, veja **Fixar em um release** abaixo.

No Windows e no Ubuntu, as configurações do hospedeiro de testes (suspensão
de tela / bloqueio de tela) ficam a cargo do operador. O instalador do macOS
aplica automaticamente as configurações do hospedeiro com `-SkipPoolStorage`;
as permissões de privacidade e a configuração do armazenamento ainda exigem
ação do operador. Execute [Invoke-YurunaSetup.ps1](../../../install/Invoke-YurunaSetup.ps1) após a instalação --
veja **Configuração guiada** abaixo -- ou, apenas para as configurações do
hospedeiro, `framework/host/<platform>/Enable-TestAutomation.ps1`.

| Hospedeiro | Instalador | Notas de configuração |
|------|-----------|-------------|
| macOS UTM | [macos.utm.sh](../../../install/macos.utm.sh) | [macOS UTM ...](../../../framework/host/macos.utm/README.md) |
| Windows Hyper-V | [Install-YurunaHyperVHost.ps1](../../../install/Install-YurunaHyperVHost.ps1) | [Windows Hyper-V ...](../../../framework/host/windows.hyper-v/README.md) |
| Ubuntu KVM/libvirt | [ubuntu.kvm.sh](../../../install/ubuntu.kvm.sh) | [Ubuntu KVM/libvirt ...](../../../framework/host/ubuntu.kvm/README.md) |

<a id="420f54a5-0002"></a>

## Configuração guiada

O instalador acima coloca os pacotes e o repositório na máquina. O
[Invoke-YurunaSetup.ps1](../../../install/Invoke-YurunaSetup.ps1) configura um **hospedeiro de grupo**,
um **hospedeiro autônomo** ou um **laboratório**.

```
pwsh install/Invoke-YurunaSetup.ps1                    # interactive
pwsh install/Invoke-YurunaSetup.ps1 -WhatIf            # print the ordered task list, change nothing
pwsh install/Invoke-YurunaSetup.ps1 -AnswerFile a.yml  # unattended, same code path
pwsh install/Invoke-YurunaSetup.ps1 -LogLevel Debug    # everything the run and its children can say
```

| Modo | O que ele configura |
|------|-----------------|
| **Hospedeiro de grupo** (Pool worker) | Entra em um laboratório Syzygy existente pelo endereço do proxy de cache. Descobre os serviços do laboratório, cadastra o hospedeiro e o adiciona ao grupo Syzygy do laboratório se ele ainda não pertencer a um grupo. Um laboratório configurado antes dos grupos Syzygy o adiciona ao grupo `default`. Sem nenhum dos dois, o hospedeiro fica sem grupo e a configuração emite um aviso. |
| **Hospedeiro autônomo** (Standalone host) | Uma máquina que executa os testes sozinha: configurações do hospedeiro, armazenamento, o proxy de cache e o serviço de stash. |
| **Laboratório** (Lab) | Um laboratório Syzygy ao qual outras máquinas se conectam: armazenamento compartilhado, o proxy de cache, o serviço de stash, o serviço de controle do grupo e o agente de download, este hospedeiro cadastrado e o grupo próprio do Syzygy, `syzygy-<host platform>-N` (por exemplo, `syzygy-macos-159`), em que `N` é o sufixo dos nomes das VMs de serviço. |

Para entrar no Syzygy, responda **Yes** (Sim) à primeira pergunta da
configuração e informe a URL da página inicial do proxy de cache, por exemplo
`http://192.168.7.42/`. Use o endereço de um laboratório em que você confia.
A configuração usa o token atual do laboratório exibido no painel,
descobre o agente de download e o serviço de controle do grupo e configura o proxy de cache,
a confiança no espelho Git e o armazenamento compartilhado do laboratório.
Se a máquina tiver VMs de serviço ou compartilhamentos SMB locais, a
configuração lista esses recursos e pede confirmação antes de removê-los.
Os dados dos compartilhamentos permanecem no disco após a remoção.

Para configurar um hospedeiro de grupo sem interação, use `setup.type: worker`
e `syzygy.address` no arquivo de respostas. Defina
`syzygy.retireLocalServices: true` para autorizar a conversão de um hospedeiro
que já fornece serviços locais. Os arquivos de respostas gerados para
hospedeiros de grupo definem esse valor como `false` para a próxima máquina.

Hospedeiros autônomos e laboratórios podem usar **compartilhamentos SMB
locais** ou **compartilhamentos NAS existentes**. Crie os compartilhamentos
NAS e suas contas antes da configuração. O modo autônomo usa
compartilhamentos locais por padrão e também oferece **nenhum** para dispensar
o armazenamento e o serviço de stash.

A configuração do NAS prepara e verifica **o armazenamento do grupo e do
stash**. Nos arquivos de respostas, `storage.networkPath` e
`storage.networkUser` continuam identificando o caminho e a conta do grupo.
`storage.stashStorageNetworkPath` e `storage.stashStorageSmbAccount`
identificam o compartilhamento de rede e a conta de armazenamento do stash.
Valores omitidos usam a configuração `networkStorage.*` existente,
oferecida como padrão nas perguntas interativas.
Os caminhos locais de montagem existentes são preservados; os padrões da
plataforma preenchem os caminhos ausentes. Uma substituição escolhida é
informada como `previous -> new` antes da gravação da configuração, e o arquivo
anterior é mantido como backup.

Enter mantém o padrão existente exibido entre colchetes. Um caminho NAS
obrigatório sem padrão precisa ser informado; uma resposta em branco repete
imediatamente a mesma pergunta. Informe o compartilhamento e a conta reais de
cada camada. Os caminhos de exemplo mostram a sintaxe; a configuração não
deduz um local ausente do stash a partir do grupo.

Antes de iniciar as operações de backend, a configuração interativa do NAS
solicita a senha de cada conta SMB sem exibir o que é digitado. Pressione Enter
para manter a credencial armazenada no cofre; uma conta sem credencial
armazenada exige sua senha real no NAS. Essas senhas são distintas da solicitação
do sudo pela **senha do seu login** no Ubuntu e no macOS. A autorização do sudo
é obtida uma única vez, no início, somente quando necessária. As etapas e os
scripts filhos seguintes não solicitam senhas.

As senhas nunca são gravadas no arquivo de respostas nem no log de configuração.
Para execuções sem interação com `-AnswerFile`, preencha previamente as entradas
SMB no cofre usando [as instruções de credenciais SMB](../../test-config.md#setting-the-smb-passwords-in-the-vault)
e autorize o sudo com `sudo -v` no Ubuntu ou no macOS quando necessário.
Credenciais ausentes interrompem a etapa de armazenamento; a configuração não
inventa senhas para o NAS.
As respostas obrigatórias do NAS precisam estar no arquivo de respostas ou na
configuração existente. Sem `-AnswerFile`, entrada ou saída redirecionada ou
capturada interrompe a execução quando uma pergunta não pode chegar a um
operador, em vez de selecionar um padrão que ninguém viu.

A configuração usa os scripts do repositório.
Nos hospedeiros autônomos e nos hospedeiros Syzygy, a configuração prepara
o armazenamento **antes** de iniciar as VMs de serviço.
Sem armazenamento, o serviço de stash termina com o código 1.
O proxy de cache usa a configuração de armazenamento ao criar os dados
de inicialização do convidado.

Se a configuração parar antes da última etapa, execute o comando de novo.
O script ignora as etapas já concluídas.
No Windows, o script obtém privilégios de administrador uma vez no início.
Ao final da execução guiada, o script salva as respostas em um arquivo.
Você pode usar esse arquivo para configurar o próximo hospedeiro.

A configuração registra cada execução, inclusive as prévias, em
`data/log/setup.<yyyy.MM.dd.HH.mm>.log`. Ela mostra o nome do arquivo no início e no fim.
O log registra cada pergunta, a resposta e se alguém a escolheu. Inclui cada etapa e seu
resultado, a linha de comando e o código de saída de cada script filho e o relatório
final.

A configuração salva a saída de cada script filho em um log separado e a inclui no log
principal. Os scripts filhos têm a entrada padrão fechada e o PowerShell é executado em
modo não interativo. Por isso, todas as perguntas e solicitações de credenciais ocorrem
antes da execução dos scripts. No Windows, o processo com permissões de administrador
continua a usar o mesmo log.

O log recebe tudo isso independentemente do que diga `-LogLevel` -- o nível
decide quanto disso também chega ao terminal e quanto os scripts filhos
dizem ali. É a [cascata compartilhada](../../loglevels.md): de `Error` a
`Debug`, obtida de `logLevel:` em `config/current/test.config.yml` quando o parâmetro
é omitido, e repassada a todos os scripts que a execução inicia --
incluindo os construtores de imagem e de VM de cada convidado -- de modo
que `-LogLevel Debug` é a configuração indicada para uma preparação que falhou
em algum ponto dentro de um script filho.

Para saber o que é um laboratório e como os hospedeiros entram em um, veja
[docs/lab-operator.md](../../lab-operator.md).

<a id="420f54a5-0003"></a>

### Devolvendo uma máquina ao estado original

O [operate/lab/Disable-TestAutomation.ps1](../../../operate/lab/Disable-TestAutomation.ps1)
restaura as configurações do hospedeiro que o `Enable-TestAutomation` alterou, a
partir da captura que o Enable gravou antes de alterar qualquer coisa:

```
pwsh operate/lab/Disable-TestAutomation.ps1 -WhatIf        # show what would be restored
pwsh operate/lab/Disable-TestAutomation.ps1
pwsh operate/lab/Disable-TestAutomation.ps1 -StopServices  # also stop the service VMs
```

Ele reverte apenas configurações. Pacotes, módulos do PSGallery, concessões
TCC do macOS, o cofre de credenciais, repositórios e imagens clonados e
tudo o que o questionário de armazenamento gravou são **relatados, na
maioria das vezes com o comando a executar** em vez de removidos --
desmontar tudo isso em um "desativar configurações" é uma surpresa. Em um
hospedeiro habilitado por uma versão anterior à captura, só é removido o que
é comprovadamente nosso -- a regra de firewall da porta de status e a regra
ICMP do Yuruna no Windows, a regra `ufw` da porta de status no Ubuntu, e
**absolutamente nada no macOS**, que não acrescenta objetos próprios. Todas
as demais configurações são deixadas intactas e apenas relatadas, porque
restaurar um padrão presumido continua sendo uma mudança que ninguém
pediu.

Ele se recusa a executar enquanto um executor de testes for dono do
diretório de runtime do hospedeiro. Detalhamento completo em
[docs/operator.md](../../operator.md#putting-the-machine-back).

<a id="420f54a5-0004"></a>

## One-liners remotos

Cada one-liner acrescenta `?nocache=<timestamp>` incondicionalmente. A
instalação acontece uma única vez por hospedeiro novo, e um instalador
desatualizado em cache é o pior tipo de desatualização (o operador não
tem como perceber, e reexecutar a partir do README é o caminho de
recuperação documentado). Para o cache-buster `YurunaCacheContent`,
válido para todo o sistema e respeitado por todos os OUTROS one-liners do
Yuruna (fetch-and-execute, instalações de carga de trabalho no
convidado), veja [docs/caching.md](../../caching.md).

**macOS UTM** (cole no Terminal):

```
/bin/bash -c "$(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/macos.utm.sh?nocache=$(date +%Y%m%d%H%M%S)")"
```

**Windows Hyper-V** (cole no PowerShell ou no Windows PowerShell; ele
mesmo eleva privilégios):

```
irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1?nocache=$(Get-Date -Format yyyyMMddHHmmss)" | iex
```

**Ubuntu KVM/libvirt** (cole no Terminal):

```
bash <(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/ubuntu.kvm.sh?nocache=$(date +%Y%m%d%H%M%S)")
```

A linha do Ubuntu usa substituição de processo (`bash <(curl ...)`) em vez
do formato `bash -c "$(curl ...)"` do macOS. Ambas chegam ao mesmo script,
mas a substituição de processo o mantém como um argumento de arquivo real
para o bash, o que contorna um caso limite de stdin/prompt do sudo em que
alguns terminais do Ubuntu apresentam falhas.

> Os comandos acima fazem uma **instalação não verificada** porque o
> pipe executa os bytes antes que seja possível verificá-los. Eles buscam a
> referência móvel `refs/heads/main`, e o clone resultante **acompanha `main` e se atualiza
> automaticamente a cada ciclo** (veja **Fixar em um release** abaixo).
> Para uma **instalação verificada**, siga as etapas abaixo.

<a id="420f54a5-0005"></a>

## Fixar em um release (desativar a atualização automática)

Para congelar um hospedeiro no release atual -- a versão que está no arquivo
`VERSION` do repositório no momento da instalação -- adicione `-PinVersion`
(Windows) / `PIN_VERSION=1` (macOS, Ubuntu).

**Pela web (fixado):**

macOS UTM:

```
PIN_VERSION=1 /bin/bash -c "$(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/macos.utm.sh?nocache=$(date +%Y%m%d%H%M%S)")"
```

Windows Hyper-V (um `irm | iex` em pipe não aceita parâmetros, então crie
um scriptblock a partir dos bytes obtidos e passe o switch):

```
& ([scriptblock]::Create((irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1?nocache=$(Get-Date -Format yyyyMMddHHmmss)"))) -PinVersion
```

Ubuntu KVM/libvirt:

```
PIN_VERSION=1 bash <(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/ubuntu.kvm.sh?nocache=$(date +%Y%m%d%H%M%S)")
```

**Localmente, a partir da raiz do repositório (fixado):**

```
# Windows
.\install\Install-YurunaHyperVHost.ps1 -PinVersion

# macOS  (env var or flag, equivalent)
PIN_VERSION=1 bash install/macos.utm.sh
bash install/macos.utm.sh --pin-version

# Ubuntu  (env var or flag, equivalent)
PIN_VERSION=1 bash install/ubuntu.kvm.sh
bash install/ubuntu.kvm.sh --pin-version
```

Para fixar em um *outro release específico* em vez do que vem embutido
neste instalador, passe a tag diretamente: `-YurunaBranch 2026.06.20` /
`YURUNA_BRANCH=2026.06.20`.

<a id="420f54a5-0009"></a>

## Instalar para todos os usuários

Uma instalação assistida pede direitos de administrador apenas para as
etapas que precisam deles e instala o que pode para a conta que a executa.
Adicione a opção para todos os usuários quando preparar um hospedeiro para
todas as contas, como faz um administrador na primeira execução em um
hospedeiro de laboratório
([guia do operador, A.1](../operator.md#a1-instalar-o-framework)):
`--all-users` ou `YURUNA_ALL_USERS=1` no macOS e no Ubuntu, `-AllUsers` no
Windows.

- **Ubuntu.** Sem a opção, o instalador lista aquilo para que precisa de
  root antes da primeira alteração e pede o `sudo` uma vez, somente quando
  essa lista não está vazia, de modo que uma execução em um hospedeiro
  preparado não precisa de `sudo`. Um PowerShell ausente é instalado apenas
  para a conta, sob `~/.local`. Ele deixa os pacotes instalados em suas
  versões e lista os mais novos no final. Com a opção, ele pede o `sudo` no
  início e executa todas as etapas, inclusive as atualizações.
- **macOS.** Toda execução assistida pede o `sudo` uma vez, para as
  configurações do hospedeiro. Executado sozinho, o script de configurações
  do hospedeiro só pede quando encontra uma configuração a mudar. Sem a
  opção, ele não escreve `/usr/local/bin/utmctl` onde um shell de login já
  encontra o `utmctl` do UTM.
- **Windows.** Sem a opção, um hospedeiro em que todo pacote para a máquina
  está instalado, o Hyper-V está implantado, o checkout pertence a esta conta
  e nenhum executor de testes deixou seu estado nele nem em `~\.yuruna` roda
  sem aviso do UAC e não atualiza nenhum pacote para a máquina; o executor
  então precisa de uma janela elevada. Nos
  outros casos a execução é elevada por inteiro: um Git ou GitHub CLI
  ausente é instalado só para a conta, antes do aviso do UAC, e um
  `windows_exporter` ausente fica para o executor de testes, que o instala no
  seu primeiro ciclo. Com a opção, a execução é sempre elevada, e o Git e o
  GitHub CLI são instalados para a máquina.

As execuções não assistidas da atualização do hospedeiro ignoram a opção e
executam todas as etapas.

**A partir da web:**

macOS UTM:

```
/bin/bash -c "$(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/macos.utm.sh?nocache=$(date +%Y%m%d%H%M%S)")" _ --all-users
```

Windows Hyper-V:

```
& ([scriptblock]::Create((irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1?nocache=$(Get-Date -Format yyyyMMddHHmmss)"))) -AllUsers
```

Ubuntu KVM/libvirt:

```
bash <(curl -fsSL "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/ubuntu.kvm.sh?nocache=$(date +%Y%m%d%H%M%S)") --all-users
```

**Localmente, a partir da raiz do repositório:**

```
# Windows
.\install\Install-YurunaHyperVHost.ps1 -AllUsers

# macOS  (env var or flag, equivalent)
YURUNA_ALL_USERS=1 bash install/macos.utm.sh
bash install/macos.utm.sh --all-users

# Ubuntu  (env var or flag, equivalent)
YURUNA_ALL_USERS=1 bash install/ubuntu.kvm.sh
bash install/ubuntu.kvm.sh --all-users
```

<a id="420f54a5-0006"></a>

## Instalação verificada (release assinado)

> Disponível para **tags** de release publicadas. Os artefatos de
> assinatura (`install.sha256.sig`, `install/keys/`) são publicados pela
> primeira vez no release `2026.06.12`; para uma tag anterior, use
> a instalação não verificada acima.

Um release com tag publica, ao lado de cada instalador:

- `install/install.sha256` -- o SHA-256 dos três instaladores, e
- `install/install.sha256.sig` -- a assinatura RSA destacada do manifesto,

verificáveis com a chave pública incluída
`install/keys/yuruna-release-signing.pub` (`.pem` para o `openssl`, `.xml`
para o Windows PowerShell). Isso protege contra um CDN/mirror comprometido
ou uma referência movida -- não apenas contra corrupção no mesmo canal.
**Confirme primeiro a impressão digital da chave por um canal
independente** (veja [install/keys/README.md](../../../install/keys/README.md)):

```
SHA-256(DER public key) = 14fce044df5de1ebbac6fdeae8d4f87abac618393f06e32748b7ef4571c5c337
```

Os dois trechos recusam a execução, a menos que todos os downloads tenham
sucesso, a assinatura do manifesto seja verificada e o SHA-256 do instalador
seja igual ao da única linha do manifesto cujo caminho é exatamente o arquivo
baixado -- um hash que aparece em outra linha, ou em qualquer outro ponto do
manifesto, não conta.

**Windows Hyper-V** (PowerShell 5.1+; usa .NET, sem ferramentas extras). O
bloco é uma única instrução, então uma verificação que falha o interrompe mesmo
quando o console executa as linhas coladas uma de cada vez:

```
& { $ErrorActionPreference='Stop'; $base='https://raw.githubusercontent.com/alissonsol/yuruna/refs/tags/2026.12.18'; $t=Join-Path $env:TEMP ('yuruna-install-'+[guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Force $t|Out-Null
'install/Install-YurunaHyperVHost.ps1','install/install.sha256','install/install.sha256.sig','install/keys/yuruna-release-signing.pub.xml'|%{ irm "$base/$_" -OutFile (Join-Path $t (Split-Path $_ -Leaf)) }
$k=New-Object System.Security.Cryptography.RSACryptoServiceProvider; $k.FromXmlString((Get-Content "$t\yuruna-release-signing.pub.xml" -Raw))
if(-not $k.VerifyData([IO.File]::ReadAllBytes("$t\install.sha256"),'SHA256',[IO.File]::ReadAllBytes("$t\install.sha256.sig"))){throw 'SIGNATURE INVALID -- do not run'}
$h=(Get-FileHash "$t\Install-YurunaHyperVHost.ps1" -Algorithm SHA256).Hash.ToLower(); $w=@(Get-Content "$t\install.sha256" | %{ if($_ -cmatch '^([0-9a-f]{64})  install/Install-YurunaHyperVHost\.ps1$'){ $Matches[1] } }); if($w.Count -ne 1 -or $h -cnotmatch '^[0-9a-f]{64}$' -or $w[0] -cne $h){throw 'INSTALLER HASH MISMATCH -- do not run'}
$ErrorActionPreference='Continue'; & "$t\Install-YurunaHyperVHost.ps1" }
```

**macOS UTM / Ubuntu KVM** (usa o `openssl`, presente em ambos). No Ubuntu,
defina `S=install/ubuntu.kvm.sh` na primeira linha:

```
BASE='https://raw.githubusercontent.com/alissonsol/yuruna/refs/tags/2026.12.18'; S=install/macos.utm.sh
t=$(mktemp -d); for f in "$S" install/install.sha256 install/install.sha256.sig install/keys/yuruna-release-signing.pub.pem; do curl -fsSL "$BASE/$f" -o "$t/$(basename "$f")" || { echo "DOWNLOAD FAILED: $f -- do not run"; exit 1; }; done
openssl dgst -sha256 -verify "$t/yuruna-release-signing.pub.pem" -signature "$t/install.sha256.sig" "$t/install.sha256" || { echo 'SIGNATURE INVALID -- do not run'; exit 1; }
got=$(openssl dgst -sha256 -r "$t/$(basename "$S")" | cut -d' ' -f1); want=$(awk -v p="$S" 'NF == 2 && $2 == p { print $1; n++ } END { if (n != 1) exit 1 }' "$t/install.sha256") || want=''
printf '%s\n' "$got" | grep -Eqx '[0-9a-f]{64}' && [ "$got" = "$want" ] || { echo 'INSTALLER HASH MISMATCH -- do not run'; exit 1; }
bash "$t/$(basename "$S")"
```

A assinatura destacada é produzida no momento do release pelo
`framework/tools/Update-YurunaReleaseManifest.ps1`.

Cada link na tabela acima leva ao README específico do hospedeiro, com as etapas
pós-instalação (participação em grupos, configurações de protetor de tela,
concessões TCC, etc.).

<a id="420f54a5-0008"></a>

## Reparo de um hospedeiro macOS instalado

`macos.utm.sh --repair` não instala software. Ele executa
`operate/lab/Invoke-HostRepair.ps1` a partir do checkout local. Esse script testa o
hipervisor e tenta fazer reparos dentro de um limite de tempo. A assinatura do instalador
autentica apenas o script que inicia o reparo. Ela não autentica o checkout nem seus
módulos. Se não confiar no checkout, reinstale o Yuruna.

Os dois sinais são obrigatórios: o argumento `--repair` e `YURUNA_REPAIR=1`.
Qualquer um deles sozinho é recusado e nada é alterado, de modo que uma
variável esquecida no ambiente não transforma uma instalação comum em um
reparo, nem um reparo em uma instalação. Releases anteriores à 2026.11.23
chamavam esses sinais de `--refresh` e `YURUNA_REFRESH=1`; o instalador agora
recusa qualquer um deles com uma mensagem que cita `--repair`, e não aceita
nenhum dos dois em seu lugar.

Instalação não verificada, fixada em uma tag de release. O `_`
ocupa a posição de `$0` que o `bash -c` dá ao texto do script, para que
`--repair` chegue como argumento:

```
YURUNA_REPAIR=1 /bin/bash -c "$(curl -fsSL 'https://raw.githubusercontent.com/alissonsol/yuruna/refs/tags/2026.12.18/install/macos.utm.sh')" _ --repair
```

Forma verificada: execute o bloco **macOS UTM / Ubuntu KVM** de **Instalação
verificada** acima com `S=install/macos.utm.sh`, substituindo a última linha
por:

```
YURUNA_REPAIR=1 bash "$t/$(basename "$S")" --repair
```

> Use a tag mostrada aqui ou uma mais recente. Um instalador de um release
> anterior ao primeiro com suporte a reparo não conhece `--repair`: ele
> ignora o argumento e executa uma **instalação completa**, incluindo a
> redefinição que remove as VMs de teste.

O código de saída é o do script de entrada: `0` quando o hospedeiro estava
saudável ou foi reparado, `1` quando o reparo foi recusado ou falhou antes de
alterar qualquer coisa (incluindo as recusas do próprio despachante) e `2`
quando o hospedeiro ainda precisa de atenção. Qualquer outro código é uma falha
que o próprio script de entrada não relatou. Um despachante que não consegue
iniciar o `pwsh`, por exemplo, termina com o código do próprio shell, como
`126` ou `127`, antes de qualquer alteração. Para ver o que um reparo faria
sem alterar nada, execute o script de entrada a partir da raiz do checkout:

```
pwsh -NoProfile -File operate/lab/Invoke-HostRepair.ps1 -WhatIf
```

O despachante existe apenas no macOS; nos outros hospedeiros, execute o script
de entrada diretamente.

<a id="420f54a5-0007"></a>

## GitHub CLI (`gh`)

Cada instalador também instala a [GitHub CLI](https://cli.github.com/)
como uma de suas etapas de pacotes (`GitHub.cli` via winget no Windows,
`brew install gh` no macOS, o repositório apt `cli.github.com` no Ubuntu).
O binário chega ao PATH, mas fica sem autenticação -- execute

```
gh auth login
```

uma vez por hospedeiro. O instalador não tem como fazer isso: a autenticação
exige um fluxo web interativo (ou colar um token de acesso pessoal) que o
operador precisa conduzir.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Última revisão: 2026.12.18

Voltar para [Yuruna](../../../README.md)
