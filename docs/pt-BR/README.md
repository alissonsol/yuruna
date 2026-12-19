<a id="42913bde-0001"></a>

# Yuruna

Um framework multiplataforma para provisionar laboratórios rapidamente e verificar cenários de uso com confiabilidade.

**O Yuruna assegura que os recursos estejam configurados para verificar componentes diante das cargas de trabalho previstas.** Projetado para fazer a transição entre protótipos frágeis e implantações empresariais robustas, o Yuruna automatiza a infraestrutura complexa necessária para testes determinísticos. Ele permite que as organizações provisionem rapidamente ambientes de hospedeiros isolados em diferentes arquiteturas, eliminando os gargalos da configuração manual e do gerenciamento de dependências. Com uma base consistente estabelecida, as equipes podem executar fluxos automatizados continuamente para garantir que cenários de uso críticos funcionem com confiabilidade sob a pressão de condições operacionais reais.

Três capacidades: configurações reproduzíveis de VMs hospedeiro/convidado para
espaços de trabalho de desenvolvimento, implantação de Kubernetes em
múltiplas nuvens e uma estrutura de testes baseada em VMs. Arquitetura e
convenções: [Arquitetura do Yuruna](../architecture.md).
Veja [arquivos de configuração e cofre](../../config/README.md) para as configurações e o histórico do hospedeiro.

| Diretório | Uso |
| --- | --- |
| [`install/`](../../install/README.md) | Instale o Yuruna e prepare um novo hospedeiro. |
| [`config/`](../../config/README.md) | Defina a configuração do hospedeiro. |
| `vault/` | Guarde as credenciais do hospedeiro e do laboratório. |
| [`operate/`](../../operate/README.md) | Execute testes e gerencie laboratórios, pools e serviços. |
| `data/` | Consulte os logs em `data/log/` e o projeto atual em `data/work/project/`. |
| [`docs/`](../operator.md) | Leia as instruções para operadores. |
| [`framework/`](../architecture.md) | Encontre os módulos e as ferramentas que os comandos usam. |

O Yuruna cria `data/` quando necessário. O Git ignora esse diretório.

<a id="42913bde-0002"></a>

## Início seguro

Leia os rascunhos online dos capítulos [0](https://yuruna.link/book/2026/ch00) e [1](https://yuruna.link/book/2026/ch01) de um livro em preparação sobre o framework Yuruna.

<a id="42913bde-0003"></a>

## Início rápido

Consulte o **Aviso de Risco para Administradores** na [Licença Yuruna](../../LICENSE.md).

**1 -- Instale os pré-requisitos.** Use o
[comando de instalação para o seu sistema operacional](../../install/README.md#remote-one-liners)
ou o script correspondente em `install/`.
O script instala as dependências e clona o framework em `~/git/yuruna`.
No Windows, o diretório é `%USERPROFILE%\git\yuruna`.
O script também prepara `config/current/test.config.yml`.

Se o script mostrar `RESTART REQUIRED`, reinicie o hospedeiro.
Execute os próximos comandos no diretório `yuruna`.

**2 -- Configure o hospedeiro.**

```
pwsh install/Invoke-YurunaSetup.ps1
```

No Windows, se necessário, [o script de configuração](../../install/README.md#guided-setup)
reinicia uma vez com privilégios de administrador.
Em um hospedeiro autônomo, o script desativa a suspensão e o bloqueio de tela.
Ele prepara o armazenamento antes de criar a VM de cache e a VM de stash.
Por fim, `Test-RunnerConfig` verifica a configuração.

**3 -- Execute seu primeiro teste.**

```
pwsh operate/Start-TestRunner.ps1
```

Acompanhe o progresso em `http://localhost:8080/status/`.
A cada ciclo, o executor cria um novo clone do projeto de exemplo.
A configuração `repositories.projectUrl` fornece a URL do projeto.
Em seguida, o executor executa as sequências do
[exemplo de site do Yuruna](https://github.com/alissonsol/yuruna-project/tree/main/example/website).

Seleção de idioma e tradução: [Idiomas e localização](../globalization.md). Português (Brasil): [documentos traduzidos](index.md).

**Mais informações.** [Guia do operador de um único hospedeiro](../operator.md) -- o runbook
completo para uma única máquina, incluindo o usuário de teste dedicado;
[guia do operador de laboratório](../lab-operator.md) -- várias
máquinas como um único laboratório.

<a id="suporte-a-host--convidado"></a>

<a id="42913bde-0004"></a>

## Suporte a hospedeiro / convidado

- hospedeiro [macOS UTM](../../framework/host/macos.utm/README.md)
  - convidados:
  [Amazon Linux 2023](../../framework/host/macos.utm/guest.amazon.linux.2023/README.md) -
  [macOS 26](../../framework/host/macos.utm/guest.macos.26/README.md) -
  [Ubuntu Server 24.04](../../framework/host/macos.utm/guest.ubuntu.server.24/README.md) -
  [Ubuntu Server 26.04](../../framework/host/macos.utm/guest.ubuntu.server.26/README.md) -
  [Windows 11](../../framework/host/macos.utm/guest.windows.11/README.md)
- hospedeiro [Windows Hyper-V](../../framework/host/windows.hyper-v/README.md)
  - convidados:
  [Amazon Linux 2023](../../framework/host/windows.hyper-v/guest.amazon.linux.2023/README.md) -
  [Ubuntu Server 24.04](../../framework/host/windows.hyper-v/guest.ubuntu.server.24/README.md) -
  [Ubuntu Server 26.04](../../framework/host/windows.hyper-v/guest.ubuntu.server.26/README.md) -
  [Windows 11](../../framework/host/windows.hyper-v/guest.windows.11/README.md)
- hospedeiro [Ubuntu KVM/libvirt](../../framework/host/ubuntu.kvm/README.md)
  - convidados:
  [Amazon Linux 2023](../../framework/host/ubuntu.kvm/guest.amazon.linux.2023/README.md) -
  [Ubuntu Server 24.04](../../framework/host/ubuntu.kvm/guest.ubuntu.server.24/README.md) -
  [Ubuntu Server 26.04](../../framework/host/ubuntu.kvm/guest.ubuntu.server.26/README.md) -
  [Windows 11](../../framework/host/ubuntu.kvm/guest.windows.11/README.md)

Depois que o sistema operacional convidado estiver em execução, teste as
cargas de trabalho:
  - [Amazon Linux 2023](../../framework/guest/amazon.linux.2023/README.md)
  - [macOS 26](../../framework/guest/macos.26/README.md)
  - [Ubuntu Server 24.04](../../framework/guest/ubuntu.server.24/README.md)
  - [Ubuntu Server 26.04](../../framework/guest/ubuntu.server.26/README.md)
  - [Windows 11](../../framework/guest/windows.11/README.md)

<a id="42913bde-0005"></a>

## Leia mais

- **[Toda a documentação](../README.md)** -- o que cada documento em `docs/` cobre
- [Lista de materiais de software](../sbom/README.md) -- inventários do repositório, do hospedeiro e do convidado
- [Ferramentas necessárias](../operator.md#42ad660e-0014) - [Soluções alternativas e perguntas frequentes](../workarounds.md) - [Roadmap](../opportunities.md#roadmap)
- [Guia do operador de um único hospedeiro](../operator.md) e [guia do operador de laboratório](../lab-operator.md)
- [Alertas por e-mail de ciclos com falha](../alerts.md) -- configure o Grafana para enviar
  um e-mail por ciclo com falha observado
- [Como contribuir](../../.github/CONTRIBUTING.md) - [Contribuidores](../../.github/CONTRIBUTING.md#contributors) - [Oportunidades](../opportunities.md)
- [Changelog](../CHANGELOG.md) - [Política de segurança](../../.github/SECURITY.md) - [Licença](../../LICENSE.md)

**Aviso de custo**: recursos de nuvem geram cobranças. Sempre remova os
[Recursos do Yuruna ...](../kubernetes.md#cleaning-up-cloud-resources) que você não estiver usando.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Última revisão: 2026.12.18
