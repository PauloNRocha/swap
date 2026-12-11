# Recuperação manual do swap

Use este procedimento quando a execução falhar e os swaps ativos não corresponderem ao estado esperado. O objetivo é recuperar capacidade de swap e alinhar a configuração de boot, sem apagar ou formatar uma área que ainda possa ser necessária.

## 1. Confira o estado atual

Não execute o script novamente, não reinicie e não use `swapoff -a` para tentar resolver uma recuperação incompleta. Aguarde o encerramento da execução anterior e registre separadamente o que está ativo no kernel e o que está no `fstab`:

```bash
sudo swapon --show=NAME,TYPE,SIZE,USED,PRIO --bytes
findmnt --fstab --types swap --output SOURCE,OPTIONS
grep -E '^(MemAvailable|SwapTotal|SwapFree):' /proc/meminfo
sudo tail -n 100 /var/log/swap_script.log
```

Não ter uma entrada de swap no `fstab` não significa que o kernel não esteja usando swap. Se o inventário falhar, não trate o resultado como uma lista vazia. Se a falha aconteceu antes de o script abrir o log, use também a saída do terminal. Procure mensagens como `Rollback incompleto`, `Não foi possível reativar` ou `Arquivo antigo restaurado, mas não reativado`.

Se o `fstab` usa UUID, descubra o caminho do dispositivo antes de comparar as listas. O kernel pode mostrar `/dev/dm-0` em vez de `/dev/mapper/...`, ou `/dev/zd0` em vez de `/dev/zvol/...`.

```bash
lsblk -o PATH,TYPE,FSTYPE,UUID,MOUNTPOINTS
uuid=UUID_REAL_DO_SWAP  # Exemplo: substitua pelo UUID registrado no fstab.
sudo blkid -c /dev/null -t "UUID=$uuid" -o device
```

Se houver mais de um resultado, um caminho não resolvido, ou um swap gerenciado por `crypttab`, hibernação ou unidade independente do systemd, identifique o responsável pela configuração antes de ativar ou substituir qualquer área. No systemd, `systemctl list-units --type=swap --all` ajuda a identificar a unidade.

## 2. Identifique os arquivos preservados

| Caminho | O que verificar |
|---|---|
| `/etc/fstab.backup.<data_hora>.<sufixo>` | Cópia anterior à troca. É criada antes de alterar o swap, se o `fstab` planejado for diferente. Confira a data e o conteúdo: uma falha ao copiar pode deixar um backup incompleto. |
| `/etc/fstab.swap.<sufixo>` | Proposta temporária, normalmente removida mesmo quando o rollback fica incompleto. Se sobrar após uma interrupção abrupta, não a use como backup nem aplique seu conteúdo sem revisão. |
| `/swapfile.work.<sufixo>/previous` | Arquivo anterior, quando o redimensionamento chegou a movê-lo. Se não estiver aí, o rollback pode já tê-lo devolvido para `/swapfile`. Confirme a identidade e o tamanho antes de reativar. |
| `/swapfile.work.<sufixo>/next` | Arquivo em preparação. Pode estar incompleto ou não ter sido aceito pelo kernel; não o use como se fosse o swap anterior. |

```bash
sudo ls -lt /etc/fstab.backup.* /etc/fstab.swap.*
sudo ls -ld /swapfile.work.*
```

Nem todos esses caminhos existirão. Use a saída da operação para associar os arquivos à execução correta. Uma falha anterior à atualização do `fstab` normalmente deixa as entradas originais intactas; o rollback não reinstala o backup automaticamente. Uma mensagem de troca concluída seguida apenas por erro de limpeza ou de recarga do systemd não significa que o swap foi revertido.

## 3. Restabeleça a capacidade

### Swap anterior em outro arquivo ou dispositivo

O script não apaga os swaps externos ao alvo. Se um deles estava ativo antes e não voltou no rollback, confira se ainda tem assinatura `TYPE=swap` e, quando a entrada usa UUID, compare o UUID do dispositivo com o do `fstab`. Não confie só no nome de um link em `/dev/disk/by-uuid/`: ele pode estar obsoleto. Não ative uma entrada que estava inativa de propósito, por exemplo com `noauto`.

```bash
origem=/dev/mapper/vg0-swap  # Exemplo: substitua pelo caminho confirmado.
sudo blkid -p -o export -- "$origem"
```

Se a identidade e a assinatura estiverem confirmadas, a área estiver inativa e a política do host permitir, reative **somente** essa área. No exemplo a prioridade anterior era `7`. Se era automática, omita `--priority`. Só informe `--discard` ou sua política se ela fazia parte da configuração anterior.

```bash
sudo swapon --priority 7 -- "$origem"
sudo swapon --show=NAME,TYPE,SIZE,USED,PRIO
```

Se a reativação falhar, mantenha qualquer swap novo que esteja ativo. Investigue o erro antes de tentar outra área. Não use `swapon -a` para adivinhar quais entradas devem voltar, nem `mkswap` ou `swapon --fixpgsz` sobre a área a recuperar.

### Swap novo ativo ou arquivo anterior no mesmo caminho

Se o novo swap ficou ativo porque o anterior não voltou, o inventário falhou ou a proteção de memória bloqueou a desativação, **mantenha-o ativo** até reduzir a carga ou recuperar outra área utilizável. Não mova ou apague um swap ativo, mesmo que ele não apareça no `fstab`.

Avalie o `USED` do novo swap, o `MemAvailable` e o espaço livre (`SIZE` menos `USED`) das outras áreas ativas. Não conte o espaço livre do próprio alvo nem a capacidade lógica de zram como memória adicional. Essa comparação é só uma estimativa e pode mudar a qualquer momento. Se a capacidade for insuficiente, incerta ou a área nova ainda for necessária à estabilidade, adie a desativação.

Somente se a desativação for segura e intencional, desative o caminho identificado individualmente e confira o resultado. Se `swapoff` falhar ou a área continuar ativa, pare aqui:

```bash
novo=/swapfile  # Exemplo: use o caminho confirmado em swapon --show.
sudo swapoff -- "$novo"
sudo swapon --show=NAME,TYPE,SIZE,USED,PRIO --bytes
```

No redimensionamento de arquivo, se `/swapfile` já voltou com o tamanho original, não o mova: reative-o se estava ativo antes e siga para a validação. Se o original estiver em `previous`, confirme que ele está inativo, pertence ao `root`, tem modo `0600`, não é um link e contém a assinatura de swap esperada:

```bash
anterior=/swapfile.work.EXEMPLO/previous  # Substitua pelo caminho preservado.
sudo stat -c '%F %a %U:%G %h %s %n' -- "$anterior"
sudo blkid -p -o export -- "$anterior"
```

Se `/swapfile` estiver ocupado por um arquivo novo **já inativo e identificado**, preserve-o em um diretório de recuperação no mesmo sistema de arquivos. Execute um comando por vez e pare se houver falha:

```bash
reserva=$(sudo mktemp -d /swapfile.recovery.XXXXXX)
sudo mv -T --no-clobber -- /swapfile "$reserva/novo"
sudo test -f "$reserva/novo"
```

Com `/swapfile` livre, devolva o arquivo anterior ao caminho original sem sobrescrever o que existir. Confira se foi movido antes de reativar `/swapfile` com as opções anteriores:

```bash
sudo test ! -e /swapfile && sudo test ! -L /swapfile &&
  sudo mv -T --no-clobber -- "$anterior" /swapfile &&
  sudo test ! -e "$anterior"
sudo blkid -p -o export -- /swapfile
```

Se houver um zvol preservado, mantenha-o enquanto sua identidade ou seu uso estiverem em dúvida. Confira o dispositivo e o dataset antes de qualquer ação; a recuperação do swap não exige excluir o volume. Se decidiu manter swap em zvol, considere o [risco de travamento sob pressão de memória](../README.md#swap-em-zfs).

```bash
zvol=/dev/zvol/rpool/swap  # Exemplo: substitua pelo zvol identificado.
readlink -e -- "$zvol"
sudo zfs get -Hp -o property,value guid,volsize "${zvol#/dev/zvol/}"
```

## 4. Ajuste o boot e valide

Compare o `fstab` atual com o backup da execução correta, se houver. `diff` retorna `1` quando encontra diferenças. Se o arquivo atual já representa a configuração desejada, não o substitua. Se precisar corrigir, preserve uma cópia do arquivo atual e ajuste somente as entradas de swap, sem sobrescrever outras mudanças feitas depois do backup.

Se recuperou a área anterior, confirme a entrada e as opções originais. Se decidiu manter a nova no próximo boot, confirme que há uma entrada para ela, por exemplo `/swapfile none swap sw 0 0` para um arquivo confirmado no caminho padrão. Retire apenas entradas que não devem mais ser usadas; não remova uma segunda área mantida de propósito.

```bash
backup=/etc/fstab.backup.EXEMPLO  # Substitua pelo backup da execução.
sudo diff -u -- "$backup" /etc/fstab
```

Se uma edição for necessária:

```bash
copia=$(sudo mktemp /etc/fstab.recuperacao.XXXXXX) &&
  sudo cp --preserve=all -- /etc/fstab "$copia"
```

Só prossiga se a cópia tiver sido criada corretamente:

```bash
sudoedit /etc/fstab
sudo findmnt --verify --verbose
```

Se o `findmnt` avisar que o alvo `none` aparece mais de uma vez, compare as origens: duas áreas distintas podem usar `none` no `fstab`, mas aliases ou UUIDs que resolvem para o mesmo dispositivo não são áreas distintas.

Em hosts com systemd, depois de validar o `fstab`, execute `sudo systemctl daemon-reload` para atualizar as unidades geradas. Isso não substitui a ativação individual de um swap que esteja inativo. Não reinicie enquanto o `fstab` apontar para uma área ausente ou enquanto a configuração de boot ainda não sustentar a capacidade necessária.

```bash
sudo swapon --show=NAME,TYPE,SIZE,USED,PRIO
findmnt --fstab --types swap --output SOURCE,OPTIONS
free -h
```

Confirme a capacidade e as prioridades esperadas no kernel e se as entradas do próximo boot apontam para as áreas corretas, sem duplicatas e respeitando `noauto`. Preserve os backups e artefatos até confirmar a recuperação. `--tune` é aplicado após a troca de swap; se precisar reverter esse perfil, siga o [procedimento de ajustes de memória virtual](../README.md#ajustes-opcionais-de-memória-virtual) com os valores efetivos registrados antes da mudança.

Referências: [swapon(8)](https://manpages.debian.org/trixie/mount/swapon.8.en.html), [findmnt(8)](https://manpages.debian.org/trixie/util-linux/findmnt.8.en.html) e [systemd.swap(5)](https://manpages.debian.org/trixie/systemd/systemd.swap.5.en.html).
