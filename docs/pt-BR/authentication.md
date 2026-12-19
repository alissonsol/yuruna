<a id="427ac634-0001"></a>

<a id="instruções-de-autenticação-do-yuruna"></a>

# Autenticação

Como um operador se autentica em cada nuvem suportada, como o pipeline
de push de componentes se autentica em um registro de contêineres de
forma não assistida e o modelo de ameaças do cofre do hospedeiro.

<a id="427ac634-0002"></a>

## Docker Desktop

- Não é necessário autenticar!

<a id="427ac634-0003"></a>

## AWS

- Crie um usuário administrador (não o usuário root) conforme a [orientação da AWS](https://docs.aws.amazon.com/IAM/latest/UserGuide/getting-started_create-admin-group.html).
- Faça login com a [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-quickstart.html) (uma vez por sessão do PowerShell):
  - `aws configure` -- informe `AWS Access Key ID`, `AWS Secret Access Key`, `Default region name`, `Default output format`.
  - Mostre a [configuração atual](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-files.html): `aws configure list`.
  - Verifique se a conta está pronta: `aws eks list-clusters`.

<a id="427ac634-0004"></a>

## Azure

- Faça login e selecione uma assinatura (uma vez por sessão do PowerShell):
  - `az login --use-device-code`
  - Se necessário: liste e defina uma assinatura padrão:
    - `az account list -o table`
    - `az account set --subscription xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxx`
    - Mostre a atual: `az account show --query "{name:name, isDefault:isDefault, id:id, user:user.name}" -o tsv`

<a id="427ac634-0005"></a>

## Google Cloud

> **Observação:** a implantação no GCP está planejada e ainda não está
> disponível -- os modelos de recurso em `framework/deployment/resources/gcp/` ainda não
> são distribuídos. Estas etapas preparam o terreno para isso.

- Inicialização única:
  - Verifique a configuração ativa no momento: `gcloud config list`
  - `gcloud init --skip-diagnostics` -- inicie uma nova configuração e projeto para não atrapalhar outros trabalhos.
  - Habilite as APIs necessárias (ajuste o nome do projeto conforme necessário). Se esta for a primeira API habilitada para o projeto, o faturamento também precisa ser habilitado.
    - <https://console.developers.google.com/apis/library/compute.googleapis.com?project=yuruna> -> `Enable API`
    - <https://console.developers.google.com/apis/library/containerregistry.googleapis.com?project=yuruna> -> `Enable API`
  - Defina uma região padrão para o projeto (de preferência a mesma região usada na configuração de recursos do OpenTofu):
    - Inspecione: `gcloud compute project-info describe --project [project]`
    - Altere: `gcloud compute project-info add-metadata --metadata google-compute-default-region=[region]`
  - Acesso ao Docker Registry do GCP:
    - Crie uma conta de serviço com a função 'Container Registry Service Agent' (ou reutilize aquela [adicionada automaticamente](https://cloud.google.com/container-registry/docs/overview#container_registry_service_account) quando você habilitou a API do Container Registry).
    - Crie o arquivo JSON de chave de acesso:
      - Abra a página de [credenciais de API](https://console.cloud.google.com/apis/credentials?project=yuruna) e clique na conta de serviço.
      - Em "Keys", selecione `Add Key` -> `Create new key` -> `JSON` -> `CREATE`. Salve o arquivo baixado como `vault/current/gcp-access-key.json`.

- Autenticação por sessão:
  - Verifique os padrões: `gcloud config list`
  - Configuração ativa: `gcloud config configurations list`; ative com `gcloud config configurations activate [configuration]`.
  - Projeto ativo: `gcloud projects list`; depois `gcloud config set project [project]`.
  - Autorize o SDK: `gcloud auth application-default login`.

<a id="427ac634-0006"></a>

## Login no registro de componentes

As etapas acima são o que um operador digita uma vez por sessão. O
pipeline de push de componentes em
[`framework/automation/Yuruna.Component.psm1`](../../framework/automation/Yuruna.Component.psm1)
faz o equivalente de forma não assistida: faz login no registro de
contêineres de destino antes de enviar a imagem compilada. Os
registros suportados (Azure ACR, AWS ECR, Google Artifact Registry,
Docker Hub, login genérico do Docker) usam, cada um, uma CLI e um
modelo de credenciais diferentes. O despachante em
[`framework/automation/Yuruna.Component.Registry.psm1`](../../framework/automation/Yuruna.Component.Registry.psm1)
pergunta ao registro de provedores de credenciais em
[`framework/automation/Yuruna.CredentialProvider.psm1`](../../framework/automation/Yuruna.CredentialProvider.psm1)
"qual é o comando de login para `<host>`?" e canaliza a resposta
pelo mesmo wrapper `Invoke-ComponentCommand` que cuida de
build / tag / push, de modo que a fase `registryLogin` compartilha
`docker.stderr.log` e `docker.rc` com o resto do pipeline.

O despachante mantém o conhecimento sobre registros fora do
`Yuruna.Component`, que não carrega nenhuma ramificação por registro
como `if ($registryLocation -like '*azurecr.io*')`. Adicionar um tipo
de registro (ECR, GAR, Docker Hub, Harbor, Nexus, ...) é uma única
chamada a `Register-CredentialProvider`; nada em `Yuruna.Component`
muda.

<a id="427ac634-0007"></a>

### Camadas

`framework/automation/` contém `Yuruna.Component` e o registro dos provedores de
credenciais.
[`framework/automation/Yuruna.CredentialProvider.psm1`](../../framework/automation/Yuruna.CredentialProvider.psm1)
define `$global:YurunaCredentialProviders`, `Register-CredentialProvider` e
`Get-CredentialProvider`. O módulo registra os cinco provedores internos. Assim, o
pipeline pode publicar componentes sem importar módulos de `framework/runner/`. Os
auxiliares exclusivos de teste
(`Get-CredentialProviderMatrix`, `Repair-Credential`,
`Clear-CredentialProvider`) permanecem em
[`framework/runner/modules/Test.CredentialProvider.psm1`](../../framework/runner/modules/Test.CredentialProvider.psm1),
que importa o módulo de automação com `-Global` e reexpõe
`Register`/`Get` aos chamadores de teste. O arquivo-ponte
[`framework/automation/Yuruna.Component.Registry.psm1`](../../framework/automation/Yuruna.Component.Registry.psm1)
concentra o despacho em um único lugar.

<a id="427ac634-0008"></a>

### Superfície pública

| Função | Módulo | Usada por |
|---|---|---|
| `Register-CredentialProvider -Type -Pattern -Authenticator [-LoginCommand]` | `Yuruna.CredentialProvider` | Registros embutidos no carregamento do módulo; módulos externos podem adicionar mais |
| `Get-CredentialProvider -Target` | `Yuruna.CredentialProvider` | Despachante; introspecção |
| `Get-CredentialProviderMatrix` | `Test.CredentialProvider` | Disponível para uma matriz de capacidades; sem chamador hoje |
| `Repair-Credential -Target` | `Test.CredentialProvider` | Disponível para um chamador que queira reautenticar após um 401; **nenhum invocador automático hoje** |
| `Clear-CredentialProvider` | `Test.CredentialProvider` | Apenas testes |
| `Resolve-ComponentRegistryLogin -RegistryLocation` | `Yuruna.Component.Registry` | O pipeline de push; retorna a string do comando de login ou `$null` |

Cada provedor expõe dois scriptblocks:

- **`Authenticator`** -- o ponto de entrada de reautenticação
  (`Repair-Credential`, se algum chamador o invocar). Executa a autenticação
  no próprio processo (chama `az acr login`,
  `gcloud auth print-access-token | docker login`, ...). Retorna `[bool]`.
- **`LoginCommand`** -- pipeline em lote
  (push do `Yuruna.Component`). Retorna a string de comando de shell que o
  pipeline de push canaliza pelo seu próprio wrapper de log, ou `$null`
  quando o ambiente não tem as credenciais.

<a id="427ac634-0009"></a>

### Provedores embutidos

| Tipo | Padrão | Formato do comando de login |
|---|---|---|
| `azurecr` | `\.azurecr\.io(/\|$)` | `az acr login -n <registry>` |
| `ecr` | `\.dkr\.ecr\.[^.]+\.amazonaws\.com(/\|$)` | `aws ecr get-login-password --region <region> \| docker login --username AWS --password-stdin <host>` |
| `gar` | `-docker\.pkg\.dev(/\|$)` | `gcloud auth print-access-token \| docker login -u oauth2accesstoken --password-stdin https://<host>` |
| `dockerhub` | `^(index\.)?docker\.io(/\|$)` | `$env:YURUNA_DOCKER_HUB_PASSWORD \| docker login --username $env:YURUNA_DOCKER_HUB_USERNAME --password-stdin` |
| `docker-generic` | `.+` | `$env:YURUNA_REGISTRY_PASSWORD \| docker login --username $env:YURUNA_REGISTRY_USERNAME --password-stdin <host>` |

A ordem importa e é preservada: padrões mais específicos precedem o
`docker-generic`, que captura todo o resto. Um provedor que um projeto
registra fora do módulo é consultado antes de todos esses, o registrado mais
recentemente primeiro, de modo que o `docker-generic` não o encobre e um
projeto pode substituir um tipo embutido para os seus próprios hospedeiros. A
tolerância a sufixo de caminho (`(/|$)`) faz com que `foo.azurecr.io/myimage`
corresponda ao mesmo provedor que o nome do hospedeiro sem o caminho.

<a id="427ac634-000a"></a>

### Variáveis de ambiente de credenciais

O Docker Hub e o `docker-generic` leem credenciais de variáveis de
ambiente; os demais derivam a autenticação do contexto de CLI do
operador (`az login`, `aws configure`, `gcloud auth login`) configurado
acima:

| Variável de ambiente | Usada por |
|---|---|
| `YURUNA_DOCKER_HUB_USERNAME` / `YURUNA_DOCKER_HUB_PASSWORD` | provedor `dockerhub` |
| `YURUNA_REGISTRY_USERNAME` / `YURUNA_REGISTRY_PASSWORD` | provedor `docker-generic` |

Quando qualquer um dos pares de variáveis de ambiente está ausente, o
`LoginCommand` daquele provedor retorna `$null`: o pipeline de push pula
a fase de login e o auxiliar de credenciais do docker já existente do
operador cuida do push. Esse é o padrão "nenhum login necessário" para
qualquer registro sem credenciais fornecidas por um provedor.

<a id="427ac634-000b"></a>

### Adicionando um novo tipo de registro

1. Escolha um nome de `Type` (`harbor`, `nexus`, `quay`, ...) e um
   `Pattern` de regex que corresponda ao formato do nome do hospedeiro.
2. Implemente os dois scriptblocks (`Authenticator` de autocorreção e
   `LoginCommand` em lote); retorne `[bool]` e `[string]`, respectivamente.
3. Chame `Register-CredentialProvider` no fim de
   [`Yuruna.CredentialProvider`](../../framework/automation/Yuruna.CredentialProvider.psm1)
   na ordem de registro -- padrões mais específicos primeiro.
4. O pipeline de push passa a usar o novo provedor no próximo
   reinício externo.

<a id="427ac634-000c"></a>

### Registros relacionados

- [Registro de condições de hospedeiro](../test-harness.md#host-condition-registry) -- mesma primitiva `New-YurunaRegistry`, domínio diferente.
- [Registro de E/S de hospedeiro](../host-io.md) -- o registro mais antigo, de dois níveis, que estabeleceu o padrão.
- [Despachante de remediação](../failure-schema.md#remediation-dispatcher) -- classifica um 401 como `credential_expired` e RECOMENDA a reautenticação. Ele não chama `Repair-Credential`; aplicar a recomendação é tarefa do chamador.

<a id="427ac634-000d"></a>

<a id="cofre-da-infraestrutura-de-testes--modelo-de-ameaças"></a>

## Modelo de ameaças do cofre do hospedeiro

A infraestrutura de testes mantém o cofre do hospedeiro em
`vault/current/vault.yml`. **O cofre usa YAML em texto simples.**
Guarde os segredos de produção em outro local.

O que vai parar nele:

- senhas por ciclo das contas descartáveis do sistema operacional
  convidado que a infraestrutura de testes cria (`yauser1`, `yuuser24`, `yt2sqluser`,
  etc.) em VMs de teste apagadas e reconstruídas a cada ciclo. As contas
  existem apenas dentro da VM de teste; a infraestrutura de testes troca a senha no
  primeiro contato via `Set-Password` e nunca exporta o valor para fora
  da máquina local;
- as senhas de administrador das VMs de serviço
  (`caching-proxy-service-admin`, `pool-control-service-admin`,
  `stash-admin`, `download-agent-service-admin` e o administrador do
  Grafana da VM de cache) e a senha da conta de armazenamento
  (`networkUser`);
- a chave de autenticação interna (`internal-auth-key`);
- os opcionais `dockerhub-token` e `github-mirror-token`, e a
  `github-mirror-signing-key` do dono do proxy.

Uma rotação de senha guarda o valor substituído como `previousPassword`.
Uma gravação que altera o cofre arquiva os bytes anteriores em
`vault/previous/vault.yml/`. A verificação antes do ciclo pode arquivar os
bytes exatos de um cofre ou mapeamento de usuários danificado antes de
recriá-lo. Um cofre recém-criado começa vazio.

O provedor padrão inicializa `config/current/users.yml` a partir de
`config/template/users.yml.template`. Ele pode acrescentar novas entradas
sem credenciais quando `users:` é a última chave de nível superior.
Os mapeamentos e comentários existentes são preservados.

O que nunca vai parar nele: credenciais de provedores de nuvem
(`aws configure` / `az login` / `gcloud auth ...` mantêm seus próprios
arquivos, veja as seções acima) e chaves de host SSH (essas ficam em
`data/ssh/`).

Limite de confiança:

| Camada | Mecanismo | Por que texto puro é aceitável |
|-------|-----------|----------------------------|
| Sistema de arquivos | Os arquivos ativos do cofre e suas versões anteriores são ignorados pelo Git e acessíveis somente ao proprietário. O serviço do hospedeiro bloqueia o acesso a ambos os locais. | Um atacante com acesso de leitura ao sistema de arquivos já está na máquina do operador, com capacidade equivalente ou maior. |
| Processo | Leituras e gravações normais usam o bloqueio do cofre. A substituição do arquivo é atômica. As prévias somente leitura consultam o snapshot atômico atual. | Ciclos concorrentes não podem corromper o arquivo; não é um controle de confidencialidade. |
| Auditoria | Leituras / escritas / rotações normais acrescentam uma linha JSON a `data/extension/authentication/events.log`. As prévias somente leitura não gravam eventos de auditoria. Senhas nunca aparecem no log. | Detecção de adulteração, não criptografia. |

As prévias dos construtores de VMs de serviço usam a capacidade opcional
`Get-Password -ReadOnly` do provedor selecionado. O provedor padrão lê os
dados existentes de mapeamento e cofre sem inicializar arquivos, mesclar
usuários do modelo, gerar uma senha ou registrar a leitura. Ele retorna uma
string não vazia já armazenada, ou null quando a compilação normal pode gerar
uma credencial automática ausente. Uma credencial explicitamente mapeada que
esteja ausente, ou um valor armazenado inutilizável, ainda recusa o plano.
Um provedor personalizado precisa declarar o parâmetro de leitura segura para
uma prévia; as compilações normais mantêm o contrato existente do getter.

`-ProposedSecret` é aceito somente com `-ReadOnly`. Ele simula uma gravação
planejada de `Set-Password` na entrada do nome lógico, sem alterar essa entrada.
Quando `users.yml` mapeia o getter para outra chave do cofre, o getter continua
lendo essa chave mapeada; fornecer um valor lógico proposto não cria nem
substitui a credencial mapeada.

Ao estender a infraestrutura de testes para operar um sistema de produção,
mantenha as credenciais de produção em um cofre separado. Conecte uma extensão de
autenticação separada (veja [API de extensões](../extensions-api.md))
apoiada em DPAPI / chaveiro do sistema / um gerenciador de segredos de
verdade. A extensão `default` de hoje é intencionalmente mínima.

Implementação:
[`framework/runner/extension/authentication/default.psm1`](../../framework/runner/extension/authentication/default.psm1)
(o comentário de cabeçalho dela traz um ponteiro de uma linha de volta
para esta seção).

---

<a id="427ac634-000e"></a>

## O MCP não acrescenta nenhum tipo de credencial

O framework central e todos os daemons Go do Yuruna, exceto
`caching-proxy-parser-service`, servem o Model Context Protocol
(veja [API de extensões -- endpoints MCP](../extensions-api.md#mcp-endpoints)), e
nenhum deles introduz um novo segredo, sessão ou limite de confiança para
fazer isso.

- Uma **ferramenta que altera o estado** usa a mesma verificação do token do
  laboratório que sua rota HTTP. Ao recusar uma chamada, informa os mesmos
  códigos de motivo: `auth-unconfigured` quando o serviço não tem uma via de
  autenticação configurada e `lab-token-unavailable` quando o validador está
  inacessível. Cada serviço mantém uma única regra para decidir se o chamador
  pode alterar o estado. O MCP consulta essa regra.
- Uma **ferramenta somente leitura** tem exatamente a mesma exposição que a
  rota que encapsula. Por decisão de projeto, essas rotas e ferramentas são
  abertas na LAN confiável.
- Os operadores continuam usando o **token rotativo do laboratório**. O MCP
  não gera, armazena nem encaminha esse token. Para usar uma ferramenta que
  altera o estado, o cliente apresenta a mesma chave de autenticação interna
  que a automação apresenta à rota.
- O **servidor stdio do framework central não guarda credencial alguma**, porque
  o transporte dele é o limite: ele não tem listener, e um processo que lê o
  stdin de um operador pode fazer exatamente o que aquele operador já pode fazer
  digitando o comando ele mesmo.

A consequência prática é que revogar ou rotacionar a chave de autenticação interna
fecha a superfície MCP exatamente como fecha a HTTP -- não há um segundo
lugar para procurar.

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Última revisão: 2026.12.18

Voltar para [Yuruna](../../README.md)
