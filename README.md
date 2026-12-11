# Provisionamento de SWAP para Debian e Ubuntu
<p align="center">
  <img src="https://img.shields.io/badge/version-1.7.0-blue.svg" alt="Versão">
  <img src="https://img.shields.io/badge/license-MIT-green.svg" alt="Licença">
  <img src="https://img.shields.io/badge/platform-Linux-lightgrey.svg" alt="Plataforma">
  <img src="https://img.shields.io/badge/shell-Bash-yellow.svg" alt="Shell">
  <a href="https://github.com/PauloNRocha/swap/actions/workflows/testes.yml"><img src="https://github.com/PauloNRocha/swap/actions/workflows/testes.yml/badge.svg" alt="Testes automatizados"></a>
</p>

Script em Bash para provisionar e ajustar SWAP em hosts Debian e Ubuntu. O fluxo detecta o backend compatível com o filesystem em uso, aplica a configuração persistente no sistema e registra a execução em log.

## Sumário

- [Visão geral](#visão-geral)
- [Compatibilidade](#compatibilidade)
- [Escopo operacional](#escopo-operacional)
- [Lógica de tamanho automático](#lógica-de-tamanho-automático)
- [Pré-requisitos](#pré-requisitos)
- [Operação](#operação)
- [Simulação com `--dry-run`](#simulação-com---dry-run)
- [Ajustes opcionais de memória virtual](#ajustes-opcionais-de-memória-virtual)
- [Fluxo de execução](#fluxo-de-execução)
- [Artefatos e alterações](#artefatos-e-alterações)
- [Validação pós-execução](#validação-pós-execução)
- [Testes de regressão](#testes-de-regressão)
- [Limitações](#limitações)
- [Observações operacionais](#observações-operacionais)
- [Changelog](#changelog)
- [Licença](#licença)
- [Créditos](#créditos)

## Visão geral

O `swap.sh` provisiona swap com persistência no boot. Se encontrar swap em outro arquivo ou dispositivo, só o substitui com confirmação no terminal ou com a opção explícita `--replace-existing`. No terminal, também compara o tamanho do próprio `/swapfile` com o recomendado.

- Raiz em ext2, ext3, ext4 ou XFS: usa `/swapfile`. Se a raiz estiver em um LV, o arquivo ocupa espaço dentro do filesystem desse LV; o script não altera a estrutura do LVM.
- Raiz em Btrfs: usa `/swapfile` com NOCOW e verifica se o arquivo atende às restrições de mapeamento do Btrfs.
- Raiz em ZFS: pode usar `/dev/zvol/<pool>/swap` mediante autorização. O script não redimensiona nem recria um zvol de swap já ativo.

Além da criação do swap, o script:

- cria backup do `/etc/fstab` antes de alterá-lo;
- atualiza o `/etc/fstab`;
- registra mensagens de provisionamento em `/var/log/swap_script.log`.

Por padrão, o script só gerencia o swap. Para aplicar também ajustes de memória virtual, use [`--tune`](#ajustes-opcionais-de-memória-virtual).

## Compatibilidade

- Debian e Ubuntu.
- Execução como `root` ou com `sudo`.
- Suporte a ZFS no sistema raiz com criação de swap via `zvol`.
- Tamanhos personalizados em MiB (`M`) ou GiB (`G`), com sufixo em maiúsculas ou minúsculas.

## Escopo operacional

- Detecta a quantidade de RAM instalada.
- Inventaria swaps ativos e persistentes antes de decidir o que fazer. Se o inventário falhar, não altera o swap.
- Usa o tamanho automático sem `--size`. Mantém um `/swapfile` adequado e, no terminal, pede confirmação antes de redimensionar um arquivo que não esteja no tamanho recomendado.
- Verifica espaço disponível apenas se precisar alocar um novo arquivo ou volume.
- Antes de cada desativação de swap, compara seu uso com a RAM disponível e o espaço livre nos outros swaps ativos.
- Antes de migrar swaps compatíveis do `fstab`, mostra o estado e o tamanho das áreas existentes e pede confirmação no terminal. Uma vez autorizada a troca, confirma o novo swap antes de desativar os antigos e tenta reativá-los se algo falhar.
- Persiste o alvo no `fstab` sem modificar a configuração de outras montagens e sem alterar as permissões existentes do arquivo.

## Lógica de tamanho automático

Sem `--size`, o script calcula um tamanho com base na RAM total detectada no host. Se o `/swapfile` já existir, o terminal mostra se vale propor um redimensionamento. Sem terminal, o tamanho atual é preservado.

A escolha não segue a regra antiga de "swap = 2x RAM", porque essa regra costuma gerar valores exagerados em servidores modernos. Em vez disso, o script usa faixas conservadoras: hosts com pouca RAM recebem proporcionalmente mais swap, enquanto hosts com mais RAM recebem um limite mais controlado.

| RAM detectada | Swap automático |
|---:|---:|
| até `512 MiB` | `1G` |
| até `1 GiB` | `2G` |
| até `2 GiB` | `3G` |
| até `4 GiB` | `4G` |
| até `8 GiB` | `6G` |
| até `16 GiB` | `8G` |
| acima de `16 GiB` | `16G` |

Essa lógica atende bem a uso geral em Debian/Ubuntu, especialmente em servidores pequenos, VPS e hosts onde o objetivo é evitar ausência total de swap.

O cálculo automático não tenta dimensionar swap para hibernação, banco de dados, virtualização pesada ou políticas específicas de produção. Nesses casos, defina o valor manualmente:

```bash
sudo ./swap.sh --size 4G
```

## Pré-requisitos

- Sistema baseado em Debian ou Ubuntu.
- Permissões administrativas.
- Espaço em disco suficiente para o tamanho de swap desejado.
- Em ambientes Btrfs, pacote `btrfs-progs` com os subcomandos `filesystem mkswapfile` e `inspect-internal map-swapfile`.
- Em ambientes ZFS, utilitário `zfs` disponível no sistema.

## Operação

Clone o repositório, entre no diretório do projeto e dê permissão de execução ao script:

```bash
git clone https://github.com/PauloNRocha/swap.git
cd swap
chmod +x swap.sh
```

Execução com tamanho automático:

```bash
sudo ./swap.sh
```

Execução com tamanho definido manualmente:

```bash
sudo ./swap.sh --size 4G
sudo ./swap.sh --size 512M
sudo ./swap.sh --size 2g
```

Em um terminal, se o único swap for o próprio `/swapfile`, o script mostra a capacidade atual e o tamanho recomendado pela RAM (ou o solicitado com `--size`). Se forem equivalentes, mantém o arquivo sem perguntar. Se o tamanho atual for maior ou menor, mostra a mudança proposta e pede confirmação antes de redimensionar.

Se houver outro swap compatível no `fstab` (por exemplo, `/swap.img`), o script mostra também qual alvo vai usar. Para swaps ativos, exibe a capacidade útil reportada pelo kernel; para inativos, exibe o tamanho alocado do arquivo ou volume.

A confirmação é `[s/N]`: responda `s` ou `sim` para prosseguir. Pressionar **Enter**, responder `n` ou encerrar a entrada preserva a configuração.

Sem terminal, `--size` permite redimensionar o próprio `/swapfile`, mas não autoriza substituir outro arquivo ou dispositivo. Use `--replace-existing` para autorizar essa substituição sem confirmação ou junto com `--size` para redimensionar sem pergunta no terminal.

Para verificar antes de decidir, execute estes comandos de leitura:

```bash
findmnt --noheadings --output SOURCE,FSTYPE --mountpoint /
swapon --show=NAME,TYPE,SIZE,USED,PRIO
findmnt --fstab --types swap --output SOURCE,OPTIONS
sudo lvs -o vg_name,lv_name,lv_size,lv_attr  # Apenas se o host usa LVM
```

Se a troca for intencional, execute em janela de manutenção. Use `--replace-existing` para autorizar a substituição sem pergunta. O exemplo abaixo troca um swap compatível do `fstab` por um arquivo de `4 GiB` e **não apaga nem redimensiona o LV antigo**. Se o alvo for um zvol, veja a autorização adicional em [Swap em ZFS](#swap-em-zfs).

```bash
sudo ./swap.sh --replace-existing --size 4G
```

O modo de migração não é um redimensionador de LVM. Ele recusa swaps ativos sem entrada correspondente no `fstab`, unidades independentes do systemd e configurações detectadas de hibernação ou swap criptografado. Nesses casos, planeje a troca manualmente.

### Simulação com `--dry-run`

Use `--dry-run` para ver os swaps ativos, as entradas atuais do `fstab`, o backend, o tamanho planejado e as alterações propostas antes de aplicar:

```bash
sudo ./swap.sh --dry-run
sudo ./swap.sh --dry-run --size 4G --tune
sudo ./swap.sh --dry-run --replace-existing --size 4G
```

A simulação usa as mesmas regras de planejamento, sem pedir nem registrar autorização. No terminal, o plano indica as confirmações pendentes para migração, redimensionamento ou uso de zvol. Quando a migração também exige aceitar o risco do ZFS, a confirmação da execução real cobre as duas decisões. Sem terminal e sem `--replace-existing`, um swap externo continua preservado. Criar, ativar ou deixar apenas um zvol de swap sem terminal exige `--allow-zvol-swap`; sem essa opção, o plano indica o bloqueio.

A simulação verifica o que pode ser consultado sem aplicar mudanças, como a configuração existente, as proteções de migração e o espaço livre no momento. Não adquire o bloqueio, não cria áreas de swap, não ativa nem desativa swap e não grava `fstab`, sysctl, backups ou logs.

**O plano descreve o estado observado naquele momento e não garante que a execução real terá sucesso.** O estado do sistema pode mudar entre a consulta e a aplicação. A alocação, o mapeamento em Btrfs, a ativação, a capacidade útil e a memória disponível antes de cada `swapoff` só são confirmados na execução real.

A saída `0` indica que o plano foi exibido ou que a configuração seria preservada. Uma proteção que impede a operação, como espaço insuficiente, encerra com erro. Depois de revisar o plano, execute novamente sem `--dry-run` para aplicar, com as opções e autorizações necessárias.

### Swap em ZFS

Usar um zvol como swap no Linux pode travar o sistema sob pressão de memória, mesmo com os parâmetros recomendados. O ZFS pode precisar de memória para atender à gravação enquanto o kernel tenta liberar memória por meio do swap. Prefira uma partição de swap fora do ZFS. O script não cria essa partição automaticamente. [Documentação do OpenZFS](https://openzfs.github.io/openzfs-docs/Basic%20Concepts/Datasets/ZVOLs.html#swap-on-a-zvol)

O script mostra o aviso antes de criar ou ativar swap em zvol e antes de retirar outros swaps para deixar o zvol como único swap configurado, mesmo se ele já estiver ativo. No terminal, o aviso faz parte da confirmação da operação, cuja resposta padrão é não. Sem terminal, ou para aceitar o risco sem pergunta, informe `--allow-zvol-swap`:

```bash
sudo ./swap.sh --allow-zvol-swap
```

Se a operação também substituir outro swap sem confirmação, use as duas opções:

```bash
sudo ./swap.sh --replace-existing --allow-zvol-swap
```

`--replace-existing` não aceita o risco do zvol por si só, e `--allow-zvol-swap` não autoriza substituir outro swap. Manter um zvol alvo já ativo sem retirar outros swaps não exige nova autorização.

Ajuda:

```bash
sudo ./swap.sh --help
```

### Ajustes opcionais de memória virtual

Sem `--tune`, o script não escreve nem reaplica ajustes no kernel ou nos arquivos de sysctl, inclusive os de versões anteriores. Executar sem a opção não desfaz ajustes antigos.

Com `--tune`, ao concluir a configuração de swap, o script tenta aplicar `vm.swappiness=10`, `vm.vfs_cache_pressure=50`, `vm.dirty_ratio=15` e `vm.dirty_background_ratio=5`. Esses valores não são uma recomendação universal: avalie a carga de trabalho e o armazenamento. Gravar os limites em porcentagem substitui os equivalentes em bytes. [Documentação do kernel Linux](https://docs.kernel.org/admin-guide/sysctl/vm.html)

O perfil fica em `/etc/sysctl.d/90-swap-script.conf`, sem editar `/etc/sysctl.conf`. Se o perfil já existir com conteúdo diferente ou não for um arquivo regular, os ajustes são ignorados. Se a aplicação falhar, o script avisa sem desfazer o swap; parte dos parâmetros pode ter sido aplicada e o arquivo pode permanecer para o próximo boot.

**Antes de aplicar:** registre os valores efetivos e se o arquivo já existe. Para cada par de limites `dirty_*`, salve a variante em bytes se estiver ativa; caso contrário, salve a porcentagem.

```bash
sudo bash <<'BASH'
set -e
backup=$(mktemp -d /var/backups/swap-tune.XXXXXX)
file=/etc/sysctl.d/90-swap-script.conf
{
  sysctl vm.swappiness vm.vfs_cache_pressure
  for key in dirty dirty_background; do
    bytes=$(sysctl -n "vm.${key}_bytes")
    if [[ "$bytes" == 0 ]]; then
      sysctl "vm.${key}_ratio"
    else
      printf 'vm.%s_bytes = %s\n' "$key" "$bytes"
    fi
  done
} > "$backup/runtime.conf"
if [[ ! -e "$file" && ! -L "$file" ]]; then
  touch "$backup/perfil-ausente"
fi
printf 'Backup: %s\n' "$backup"
BASH
```

**Aplicar e validar:** depois de confirmar que o backup terminou sem erros, execute:

```bash
sudo ./swap.sh --tune
sysctl vm.swappiness vm.vfs_cache_pressure vm.dirty_ratio vm.dirty_background_ratio \
  vm.dirty_bytes vm.dirty_background_bytes
```

Se o perfil tiver sido aplicado, os quatro valores devem corresponder aos do arquivo, e os equivalentes em bytes devem mostrar zero. Para validar a persistência, repita a leitura após um reinício planejado: arquivos `sysctl.d` cujo nome vem depois em ordem lexicográfica podem sobrescrever os valores no boot. [sysctl.d(5)](https://manpages.debian.org/trixie/systemd/sysctl.d.5.en.html)

**Reverter apenas os ajustes:** use o caminho exibido no backup e confira os arquivos registrados.

```bash
backup=/var/backups/swap-tune.XXXXXX  # Exemplo: substitua pelo caminho exibido.
sudo ls -- "$backup"
```

Se houver o marcador `perfil-ausente` e o perfil atual tiver sido criado por essa execução, sem alterações posteriores, mova-o para fora de `sysctl.d`. Se o perfil já existia ou se o script não o criou, pule este comando.

```bash
sudo mv -i -- /etc/sysctl.d/90-swap-script.conf "$backup/perfil-removido.conf"
```

Em seguida, restaure os valores efetivos:

```bash
sudo sysctl -p "$backup/runtime.conf"
```

`sysctl -p` reaplica apenas os valores registrados nesse arquivo, sem recarregar toda a configuração do sistema. Repita a leitura para conferir os valores restaurados. Se não houver backup anterior, consulte os registros ou a política do host; não use os padrões do kernel como substitutos dos valores anteriores. [sysctl(8)](https://manpages.debian.org/trixie/procps/sysctl.8.en.html)

## Fluxo de execução

Durante a execução, o script segue esta ordem:

1. Valida argumentos, privilégios e dependências e bloqueia execuções simultâneas.
2. Identifica o backend, lê o `fstab` e lista os swaps ativos.
3. Verifica se a migração é permitida. Para trocar outro swap sem terminal, exige `--replace-existing`. Se a operação também criar, ativar ou deixar como único swap um zvol, exige ainda `--allow-zvol-swap` sem terminal.
4. Reaproveita o alvo válido ou verifica o espaço e prepara uma nova área. Faz backup do `fstab` se houver mudança.
5. Ativa e verifica o alvo. Ao criar, redimensionar ou migrar swap, confere a capacidade ativa mesmo sem confirmação interativa. Na migração, só desativa os swaps anteriores depois dessa checagem.
6. Atualiza o `fstab` e recarrega as unidades do systemd quando aplicável.
7. Somente com `--tune`, persiste e tenta aplicar os ajustes de memória virtual. Não solicita reinício.

## Artefatos e alterações

Arquivos modificados pelo script:

- `/etc/fstab`
- `/etc/sysctl.d/90-swap-script.conf`, somente com `--tune` e se ainda não existir.

O script preserva dono e permissões existentes do `fstab`. Se o arquivo dedicado de sysctl já contiver configuração diferente, não o sobrescreve.

Artefatos criados pelo script:

- `/var/log/swap_script.log`
- `/swapfile` em sistemas sem ZFS, quando esse for o backend escolhido
- `/dev/zvol/<pool>/swap` em sistemas com ZFS

Backup criado quando o `fstab` muda: `/etc/fstab.backup.<data_hora>.<sufixo>`.

## Validação pós-execução

Após a aplicação, valide o estado final com:

```bash
swapon --show=NAME,TYPE,SIZE,USED,PRIO
free -h
findmnt --fstab --types swap --output SOURCE,OPTIONS
sudo tail -n 50 /var/log/swap_script.log
```

Resultado esperado:

- Se o script preservou um swap existente, a lista de dispositivos ativos e o `fstab` devem estar como antes.
- Se houve provisionamento ou migração, o alvo deve constar nos swaps ativos e no `fstab`. O kernel pode mostrar o dispositivo real do zvol (por exemplo, `/dev/zd0`) em vez do alias em `/dev/zvol/`.
- Se usou `--tune`, confira também os [valores efetivos e a persistência](#ajustes-opcionais-de-memória-virtual).

## Testes de regressão

O GitHub Actions verifica a sintaxe Bash, roda o ShellCheck e executa a suíte de regressão em contêineres oficiais do Debian 12 e 13 e do Ubuntu 22.04, 24.04 e 26.04 LTS a cada push de branch e pull request. Os testes rodam sem root, sem rede e com acesso somente de leitura ao repositório.

Para repetir as verificações localmente:

```bash
bash -n swap.sh
bash -n tests/swap-regression.sh
shellcheck -x swap.sh tests/swap-regression.sh
bash tests/swap-regression.sh
```

Execute sem `sudo`. Os testes usam fixtures e comandos simulados. Não ativam swaps reais nem alteram o `fstab` ou os parâmetros do host. A validação de boot e armazenamento real exige uma VM descartável.

## Limitações

- O foco é criação e ajuste inicial de swap, não gerenciamento avançado de múltiplos dispositivos.
- Redimensionar um `/swapfile` existente exige espaço para manter o antigo e preparar o novo. O caminho final é o mesmo: há uma breve desativação do arquivo anterior, que é preservado para rollback. Se qualquer interrupção de swap for inaceitável, planeje a troca manualmente.
- O script não redimensiona zvols. Em Btrfs, um arquivo ativo restringe snapshots do subvolume que o contém.

## Observações operacionais

- Quando o tamanho planejado é o tamanho alocado, a capacidade útil pode ser até uma página do kernel menor. Se a diferença for maior ou a capacidade exceder o plano, o script interrompe a operação sem persistir a troca e tenta recuperar o estado anterior.
- Variações de uso durante a confirmação não invalidam o plano. Antes de cada `swapoff`, inclusive durante a recuperação, o script mede o uso novamente. Se não puder verificar os dados ou se o uso exceder `MemAvailable` mais o espaço livre contabilizado nos demais swaps, não chama `swapoff`. Reduza a carga de memória ou disponibilize outro swap antes de tentar de novo.
- A capacidade lógica livre de um dispositivo zram, mesmo identificado sob outra camada de bloco, não é somada à RAM disponível: o zram armazena páginas comprimidas na própria RAM. Dispositivos de bloco que não puderem ser identificados também ficam fora dessa soma. [zram](https://docs.kernel.org/admin-guide/blockdev/zram.html)
- `MemAvailable` é uma estimativa, não uma garantia: o kernel ainda pode recusar a desativação. O PSI em `/proc/pressure/memory` pode ajudar no diagnóstico, mas o script não o usa como limite, pois ele mede tempo de espera, não capacidade. [MemAvailable](https://docs.kernel.org/filesystems/proc.html) · [PSI](https://docs.kernel.org/accounting/psi.html)
- Em hosts com ZFS, o backend de swap é `zvol`; não é usado `swapfile`.
- Durante uma migração, se algum swap antigo não puder ser reativado no rollback, o script preserva o novo para manter capacidade de swap. Nessa situação, revise `swapon --show`, o `fstab` e os caminhos informados no erro antes de repetir a operação ou reiniciar.
- O fluxo foi pensado para operação individual no host. Para automação em lote, o ideal é complementar com uma camada de orquestração e validação externa.

## Changelog

O histórico oficial de mudanças fica em [CHANGELOG.md](CHANGELOG.md). As notas de release publicadas no GitHub devem ser derivadas desse arquivo.

## Licença

Este projeto está licenciado sob a [MIT License](LICENSE).

## Créditos

- Desenvolvimento técnico: Codex (OpenAI).
- Direção do projeto, validação prática e testes em ambiente real: Paulo Rocha.
- Base técnica: `swapon(8)` do util-linux, documentação do OpenZFS e práticas operacionais comuns em Debian/Ubuntu.
- Validação estática: ShellCheck.
