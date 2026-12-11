#!/bin/bash
# shellcheck disable=SC2034
set -euo pipefail
if (( EUID == 0 )); then
  printf '%s\n' 'Execute os testes sem sudo.' >&2
  exit 1
fi

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
# shellcheck source=swap.sh
source ./swap.sh

lab=$(mktemp -d)
trap 'rm -rf -- "$lab"' EXIT

fail() {
  printf '\nFALHA: %s\n' "$*" >&2
  cat -- "$case_dir/output" "$trace" >&2
  exit 1
}

setup() {
  case_dir=$lab/$1
  mkdir -p -- "$case_dir"/{etc,run,dev,zvol/rpool}
  FSTAB=$case_dir/etc/fstab
  LOCK_FILE=$case_dir/run/lock
  SYSCTL_FILE=$case_dir/etc/sysctl.d/90-swap-script.conf
  SWAP_FILE=$case_dir/swapfile
  ZVOL_DIR=$case_dir/zvol
  LOG_FILE=$case_dir/operation.log
  CMDLINE=$case_dir/cmdline
  CRYPTTAB=$case_dir/etc/crypttab
  INITRAMFS_DIR=$case_dir/etc/initramfs-tools
  SYSTEMD_DIR=$case_dir/run/systemd
  MEMINFO=$case_dir/meminfo
  lv=$case_dir/dev/dm-0
  lv2=$case_dir/dev/dm-1
  zvol=$ZVOL_DIR/rpool/swap
  active=$case_dir/active
  usage=$case_dir/usage
  trace=$case_dir/trace
  alloc=107374182400
  filesystem=ext4
  kernel_page_size=4096
  fixture_interactive=false
  change_swap_on_recheck=false
  resize_target_on_recheck=false
  first_target_capacity=''
  target_capacity_after_off=''
  fail_show=false
  fail_usage=false
  lv_used_on_confirmation=''
  fake_zram_backend=''
  fail_block_identification=''
  target_used_after_off=''
  fail_show_after_off=false
  fail_off=
  fail_on=
  fail_restore=
  holes=false
  fail_btrfs_map=false
  fail_apply=false
  fail_fstab_move=false
  fake_crypt=false
  fake_units=
  fake_native_path=
  create_race=false
  fail_zvol_format=false
  change_guid=false
  printf 'UUID=root / ext4 defaults 0 1\n# comentario\n\n' > "$FSTAB"
  printf 'quiet\n' > "$CMDLINE"
  printf 'MemTotal: 2000000 kB\nMemAvailable: 1048576 kB\n' > "$MEMINFO"
  printf '# manter esta configuracao\nvm.swappiness=42\n' > "$case_dir/etc/sysctl.conf"
  chmod 640 "$FSTAB"
  touch -- "$active" "$usage" "$trace" "$lv" "$lv2"
  : > "$case_dir/input"
}

require_root() { :; }
interactive_terminal() { [[ "$fixture_interactive" == true ]]; }
findmnt() { case "$*" in *FSTYPE) echo "$filesystem";; *SOURCE) echo 'rpool/ROOT/debian';; *) return 99;; esac; }
findfs() {
  local config
  if [[ "${dry_run:-false}" == true ]]; then
    [[ "${BLKID_FILE:-}" == /dev/null && "${BLKID_CONF:-}" == /dev/fd/3 ]] || return 99
    config=$(cat -- "$BLKID_CONF") || return 99
    if ! grep -qx 'SEND_UEVENT=not' <<< "$config" || ! grep -qx 'CACHE_FILE=/dev/null' <<< "$config"; then return 99; fi
    printf 'findfs dry %s\n' "$1" >> "$trace"
  fi
  case "$1" in UUID=lv) echo "$lv";; UUID=lv2) echo "$lv2";; *) return 1;; esac
}
is_block_device() { [[ "$1" == "$lv" || "$1" == "$lv2" || ( "$1" == "$zvol" && -f "$zvol" ) ]]; }
blockdev() {
  [[ "$1" == --getsize64 ]] || return 99
  case "$2" in
    "$lv"|"$lv2") echo 1073741824 ;;
    "$zvol") stat -c %s -- "$zvol" ;;
    *) return 99 ;;
  esac
}
blkid() {
  local device=${*: -1}
  if [[ "$device" == "$lv" || "$device" == "$lv2" || "$device" == "$zvol" ]] ||
     [[ -f "$device" && $(head -c 4 -- "$device") == SWAP ]]; then
    echo swap
  fi
}
lsblk() {
  local device=${*: -1}
  if [[ " $* " == *' --output KNAME '* ]]; then
    [[ "$device" != "$fail_block_identification" ]] || return 1
    printf '%s\n' "${device##*/}"
    if [[ "$device" == "$fake_zram_backend" ]]; then echo zram0; fi
  else
    echo lvm
    if [[ "$fake_crypt" == true ]]; then echo crypt; fi
    echo disk
  fi
}
df() { printf 'Avail\n%s\n' "$alloc"; }
getconf() { printf '%s\n' "$kernel_page_size"; }
udevadm() { :; }
sleep() { :; }

mark_file() {
  printf SWAP | command dd of="$1" conv=notrunc status=none
}
fallocate() {
  printf 'fallocate %s\n' "$*" >> "$trace"
  [[ "$1" == -l && "$3" == -- && "$4" == "$SWAP_FILE".work.*/next ]] || return 99
  truncate -s "$2" -- "$4"
}
dd() {
  printf 'dd %s\n' "$*" >> "$trace"
  local arg outfile='' count=''
  for arg; do
    case "$arg" in of=*) outfile=${arg#of=};; count=*) count=${arg#count=};; esac
  done
  [[ "$outfile" == "$SWAP_FILE".work.*/next && "$count" =~ ^[0-9]+$ ]] || return 99
  truncate -s "$((count * 1024 * 1024))" -- "$outfile"
}
mkswap() {
  printf 'mkswap %s\n' "$*" >> "$trace"
  if [[ "$2" == "$zvol" ]]; then
    if [[ "$change_guid" == true ]]; then touch "$case_dir/guid-changed"; fi
    [[ "$fail_zvol_format" == false ]]
  else
    [[ "$2" == "$SWAP_FILE".work.*/next ]] && mark_file "$2"
  fi
}
btrfs() {
  printf 'btrfs %s\n' "$*" >> "$trace"
  if [[ "$1 $2" == 'filesystem mkswapfile' && "$5" == "$SWAP_FILE".work.*/next ]]; then
    truncate -s "$4" -- "$5"
    mark_file "$5"
  else
    [[ "$1 $2" == 'inspect-internal map-swapfile' && "$fail_btrfs_map" == false ]]
  fi
}
zfs() {
  printf 'zfs %s\n' "$*" >> "$trace"
  case "$1" in
    list)
      printf 'rpool\tfilesystem\n'
      if [[ -f "$case_dir/collision" ]]; then printf 'rpool/swap\tfilesystem\n'; fi
      if [[ -f "$zvol" ]]; then printf 'rpool/swap\tvolume\n'; fi ;;
    get)
      case "$*" in
        *available*) echo "$alloc";;
        *volsize*) stat -c %s -- "$zvol";;
        *guid*) if [[ -f "$case_dir/guid-changed" ]]; then echo 5678; else echo 1234; fi ;;
        *) return 99;;
      esac ;;
    create)
      [[ "${*: -1}" == 'rpool/swap' ]] || return 99
      truncate -s "$3" -- "$zvol"
      [[ "$create_race" == false ]] ;;
    destroy) [[ "$2" == 'rpool/swap' ]] && rm -- "$zvol" ;;
    *) return 99 ;;
  esac
}

swapon() {
  if [[ "$1" == --show=NAME,SIZE,USED ]]; then
    printf 'usage\n' >> "$trace"
    [[ "$fail_usage" == false ]] || return 1
    awk 'FILENAME == ARGV[1] { used[$1]=$2; next }
         { print $1, $2, ($1 in used ? used[$1] : 0) }' "$usage" "$active" || return 1
    return 0
  fi
  if [[ "$1" == --show=* ]]; then
    printf 'list\n' >> "$trace"
    if [[ "$change_swap_on_recheck" == true && "$(grep -c '^list$' "$trace")" == 2 ]]; then
      printf '%s 1073737728 8\n' "$lv2" >> "$active"
    fi
    if [[ "$resize_target_on_recheck" == true && "$(grep -c '^list$' "$trace")" == 2 ]]; then
      truncate -s 1M -- "$SWAP_FILE" || return 99
    fi
    if [[ -n "$lv_used_on_confirmation" && "$(grep -c '^list$' "$trace")" == 2 ]]; then
      printf '%s %s\n' "$lv" "$lv_used_on_confirmation" >> "$usage"
    fi
    [[ "$fail_show" == false ]] || return 1
    if [[ "$fail_show_after_off" == true ]] && grep -q '^off ' "$trace"; then return 1; fi
    cat -- "$active" || return 1
    return 0
  fi
  local device=${*: -1} priority=-2 bytes file_bytes
  printf 'on %s\n' "$*" >> "$trace"
  if [[ "$fail_on" == "$device" && ! -e "$case_dir/failed-once" ]]; then
    touch "$case_dir/failed-once"
    echo 'falha simulada' >&2
    return 1
  fi
  if [[ "$holes" == true ]] && ! grep -q '^dd ' "$trace"; then
    echo 'it appears to have holes' >&2
    return 1
  fi
  [[ "$fail_restore" != "$device" ]] || return 1
  if [[ "$1" == --priority ]]; then priority=$2; fi
  if [[ "$device" == "$lv" || "$device" == "$lv2" ]]; then
    bytes=1073737728
  else
    file_bytes=$(stat -c %s -- "$device") || return 99
    bytes=$((file_bytes - kernel_page_size))
  fi
  if [[ ( "$device" == "$SWAP_FILE" || "$device" == "$zvol" ) &&
        -n "$first_target_capacity" && ! -e "$case_dir/capacity-override-used" ]]; then
    bytes=$first_target_capacity
    touch "$case_dir/capacity-override-used"
  fi
  printf '%s %s %s\n' "$device" "$bytes" "$priority" >> "$active"
}
swapoff() {
  local device=${*: -1}
  printf 'off %s\n' "$device" >> "$trace"
  [[ "$device" != "$fail_off" ]] || return 2
  local capacity=''
  if [[ "$device" == "$lv" ]]; then capacity=$target_capacity_after_off; fi
  awk -v removed="$device" -v swapfile="$SWAP_FILE" -v capacity="$capacity" '
    $1 != removed {
      if ($1 == swapfile && capacity != "") $2 = capacity
      print
    }
  ' "$active" > "$active.tmp"
  command mv -- "$active.tmp" "$active" || return 99
  if [[ "$device" == "$lv" && -n "$target_used_after_off" ]]; then
    printf '%s %s\n' "$SWAP_FILE" "$target_used_after_off" >> "$usage"
  fi
}
sysctl() {
  printf 'sysctl %s\n' "$*" >> "$trace"
  [[ "$1" == -p && "$2" == "$SYSCTL_FILE" && "$fail_apply" == false ]]
}
systemctl() {
  printf 'systemctl %s\n' "$*" >> "$trace"
  case "$1" in
    list-unit-files) printf '%s' "$fake_units";;
    show) printf '%s\n' "$fake_native_path";;
    daemon-reload) :;;
    *) return 99;;
  esac
}
mv() {
  if [[ "$fail_fstab_move" == true && "${*: -1}" == "$FSTAB" ]]; then return 1; fi
  command mv "$@"
}

run() {
  local expected=$1 rc=0
  shift
  # O subshell conserva a configuração real fora das fixtures. main roda com errexit.
  (trap - EXIT; main "$@") < "$case_dir/input" > "$case_dir/output" 2>&1 &
  wait "$!" || rc=$?
  [[ "$rc" == "$expected" ]] || fail "esperava código $expected, recebeu $rc"
  printf 'OK: %s\n' "${case_dir##*/}"
}
set_lvs() {
  printf '%s 1073737728 7\n' "$lv" > "$active"
  printf 'UUID=lv none swap sw,pri=7 0 0\n' >> "$FSTAB"
  if [[ "${1:-}" == two ]]; then
    printf '%s 1073737728 8\n' "$lv2" >> "$active"
    printf 'UUID=lv2 none swap sw,pri=8 0 0\n' >> "$FSTAB"
  fi
}
set_zvol_and_lv() {
  filesystem=zfs
  set_lvs
  truncate -s 8M -- "$zvol"
  printf '%s none swap sw,pri=5 0 0\n' "$zvol" >> "$FSTAB"
  printf '%s 8384512 5\n' "$zvol" >> "$active"
}
set_existing_file() {
  truncate -s 8M -- "$SWAP_FILE"
  chmod 600 -- "$SWAP_FILE"
  mark_file "$SWAP_FILE"
  printf '%s 8384512 5\n' "$SWAP_FILE" > "$active"
  printf '%s none swap sw,pri=5 0 0\n' "$SWAP_FILE" >> "$FSTAB"
}
set_foreign_file() {
  foreign_file=$case_dir/swap.img
  truncate -s 2G -- "$foreign_file"
  chmod 600 -- "$foreign_file"
  mark_file "$foreign_file"
  printf '%s none swap sw 0 0\n' "$foreign_file" >> "$FSTAB"
  if [[ "${1:-ativo}" == ativo ]]; then
    printf '%s 2147479552 -2\n' "$foreign_file" >> "$active"
  fi
}
assert_old() { grep -qF "$lv " "$active" || fail "LV não está ativo"; }
assert_no_file() { [[ ! -e "$SWAP_FILE" ]] || fail "arquivo de swap não deveria existir"; }
assert_no_fstab_write() { cmp -s "$FSTAB" "$case_dir/original" || fail "fstab foi alterado"; }
assert_no_swap_commands() { ! grep -Eq '^(on|off|fallocate|zfs (create|destroy)) ' "$trace" || fail "operação de swap inesperada"; }

write_tuning_profile() {
  cat > "$1" <<'EOF_TUNING'
# Gerenciado pelo swap.sh
vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.dirty_ratio = 15
vm.dirty_background_ratio = 5
EOF_TUNING
}

fixture_state() {
  find "$case_dir" -mindepth 1 ! -path "$trace" ! -path "$case_dir/output" \
    -printf '%P\t%y\t%i\t%m\t%s\t%T@\t%C@\n' | LC_ALL=C sort
}

run_dry() {
  local expected=$1 before
  shift
  before=$(fixture_state)
  run "$expected" --dry-run "$@"
  [[ $(fixture_state) == "$before" ]] || fail "a simulação alterou arquivos ou diretórios"
  assert_no_swap_commands
  ! grep -Eq '^(dd |mkswap |btrfs |sysctl |systemctl daemon-reload)' "$trace" || fail "comando de escrita na simulação"
  ! grep -qF '[s/N]' "$case_dir/output" || fail "a simulação pediu uma confirmação"
}

setup lvm-preservado
set_lvs
cp "$FSTAB" "$case_dir/original"
printf 's\n' > "$case_dir/input"
run 0 --size 8M
assert_old
assert_no_file
assert_no_fstab_write
assert_no_swap_commands
[[ ! -e "$SYSCTL_FILE" ]] || fail "não deveria aplicar sysctl"

setup lvm-inativo-preservado
printf 'UUID=lv none swap defaults 0 0\n' >> "$FSTAB"
cp "$FSTAB" "$case_dir/original"
run 0
assert_no_file
assert_no_fstab_write
assert_no_swap_commands

setup raiz-ext4-em-lvm
sed -i 's|UUID=root|/dev/mapper/vg-root|' "$FSTAB"
run 0 --size 08m
grep -qF '/dev/mapper/vg-root / ext4' "$FSTAB" || fail "linha da raiz alterada"
grep -qF "$SWAP_FILE 8384512 " "$active" || fail "arquivo não ativo"
[[ "$(stat -c %a "$FSTAB")" == 640 && "$(stat -c %a "$SWAP_FILE")" == 600 ]] || fail "permissões"
[[ ! -e "${SYSCTL_FILE%/*}" ]] || fail "criou configuração de sysctl sem --tune"
! grep -q '^sysctl ' "$trace" || fail "executou sysctl sem --tune"

setup primeira-execucao-tamanho-automatico
printf 'MemTotal: 8388608 kB\n' > "$MEMINFO"
run 0
[[ "$(stat -c %s -- "$SWAP_FILE")" == 6442450944 ]] || fail "8 GiB de RAM deveriam gerar 6 GiB de swap"
grep -qF "$SWAP_FILE none swap sw 0 0" "$FSTAB" || fail "swap automático não persistido"
grep -qF "$SWAP_FILE 6442446848 " "$active" || fail "swap automático não ativado"

setup criacao-automatica-com-capacidade-menor
cp "$FSTAB" "$case_dir/original"
first_target_capacity=1044480
run 1
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "não diagnosticou divergência na primeira execução"
grep -qF "off $SWAP_FILE" "$trace" || fail "não desativou o arquivo recém-criado"
assert_no_file
assert_no_fstab_write
[[ ! -s "$active" && ! -e "$SYSCTL_FILE" ]] || fail "a criação incompleta foi mantida"

setup criacao-explicita-com-capacidade-maior
cp "$FSTAB" "$case_dir/original"
first_target_capacity=8392704
run 1 --size 8M
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "aceitou capacidade maior que o plano"
assert_no_file
assert_no_fstab_write

setup criacao-explicita-com-capacidade-exata
first_target_capacity=8388608
run 0 --size 8M
grep -qF "$SWAP_FILE 8388608 " "$active" || fail "não aceitou a capacidade exata"
grep -qF "$SWAP_FILE none swap" "$FSTAB" || fail "não persistiu o swap"

setup criacao-com-pagina-de-64k
kernel_page_size=65536
run 0 --size 8M
grep -qF "$SWAP_FILE 8323072 " "$active" || fail "não aceitou a diferença de uma página de 64 KiB"

setup confirmacao-interativa-sim
set_foreign_file
fixture_interactive=true
printf 'SIM\n' > "$case_dir/input"
run 0
grep -qF "$foreign_file: 2.00GiB (ativo; capacidade útil; abaixo da referência)" "$case_dir/output" || fail "não mostrou o tamanho atual"
grep -qF 'Tamanho de referência pela RAM: 3.00GiB.' "$case_dir/output" || fail "não mostrou a recomendação"
grep -qF "$SWAP_FILE (3.00GiB)" "$case_dir/output" || fail "não mostrou o tamanho planejado"
[[ "$(stat -c %s -- "$SWAP_FILE")" == 3221225472 ]] || fail "alocação diferente da confirmação"
grep -qF "$SWAP_FILE 3221221376 " "$active" || fail "novo swap não está ativo"
! grep -qF -- "$foreign_file" "$FSTAB" || fail "entrada antiga permaneceu"
[[ -f "$foreign_file" ]] || fail "apagou o arquivo externo"
on_line=$(grep -n '^on ' "$trace" | cut -d: -f1)
off_line=$(grep -n '^off ' "$trace" | cut -d: -f1)
(( on_line < off_line )) || fail "desativou o anterior antes de ativar o novo"

for resposta in nao enter eof; do
  setup "confirmacao-interativa-$resposta"
  set_foreign_file inativo
  fixture_interactive=true
  case "$resposta" in
    nao) printf 'n\n' > "$case_dir/input" ;;
    enter) printf '\n' > "$case_dir/input" ;;
  esac
  cp "$FSTAB" "$case_dir/original"
  run 0 --size 4G --tune
  grep -qF "$foreign_file: 2.00GiB (inativo; tamanho alocado; abaixo da referência)" "$case_dir/output" || fail "não mostrou o swap inativo"
  grep -qF 'Tamanho de referência pela RAM: 3.00GiB.' "$case_dir/output" || fail "não mostrou a referência"
  grep -qF "$SWAP_FILE (4.00GiB)" "$case_dir/output" || fail "não mostrou o tamanho solicitado"
  grep -qF 'Troca cancelada' "$case_dir/output" || fail "não confirmou o cancelamento"
  [[ ! -s "$active" && ! -e "$SYSCTL_FILE" ]] || fail "cancelamento alterou o sistema"
  ! grep -q '^sysctl ' "$trace" || fail "aplicou ajustes após cancelar a troca"
  assert_no_swap_commands
  assert_no_file
  assert_no_fstab_write
done

setup confirmacao-com-alvo-reaproveitado
set_existing_file
set_foreign_file
fixture_interactive=true
printf '\n' > "$case_dir/input"
run 0
grep -qF "$SWAP_FILE (8.00MiB)" "$case_dir/output" || fail "não mostrou o tamanho real do alvo reaproveitado"
assert_no_swap_commands

setup confirmacao-com-swap-alterado
set_foreign_file
fixture_interactive=true
change_swap_on_recheck=true
printf 's\n' > "$case_dir/input"
cp "$FSTAB" "$case_dir/original"
run 1
grep -qF 'Os swaps ativos mudaram durante a confirmação' "$case_dir/output" || fail "não detectou alteração do inventário"
assert_no_file
assert_no_swap_commands
assert_no_fstab_write

setup confirmacao-com-alvo-inativo-redimensionado
set_existing_file
: > "$active"
set_foreign_file
fixture_interactive=true
resize_target_on_recheck=true
printf 's\n' > "$case_dir/input"
cp "$FSTAB" "$case_dir/original"
run 1
grep -qF 'O arquivo ou volume de swap mudou durante a confirmação' "$case_dir/output" || fail "não detectou alteração de tamanho do alvo inativo"
assert_no_swap_commands
assert_no_fstab_write
grep -qF "$foreign_file 2147479552 " "$active" || fail "desativou o swap antigo"

setup confirmacao-com-capacidade-util
set_foreign_file
truncate -s 3G -- "$foreign_file"
printf '%s 536866816 -2\n' "$foreign_file" > "$active"
fixture_interactive=true
printf 'n\n' > "$case_dir/input"
run 0
grep -qF "$foreign_file: 512.00MiB (ativo; capacidade útil; abaixo da referência)" "$case_dir/output" ||
  fail "usou capacidade alocada em vez da capacidade ativa"
assert_no_swap_commands

setup confirmacao-com-capacidade-inesperada
set_foreign_file
fixture_interactive=true
first_target_capacity=1044480
printf 's\n' > "$case_dir/input"
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "aceitou ativação menor que o plano"
! grep -qF "off $foreign_file" "$trace" || fail "desativou o swap anterior antes de validar a capacidade"
grep -qF "$foreign_file 2147479552 " "$active" || fail "swap anterior não está ativo"
assert_no_file
assert_no_fstab_write

setup confirmacao-bloqueada-por-hibernacao
set_foreign_file
fixture_interactive=true
printf 'quiet resume=/dev/sda2\n' > "$CMDLINE"
printf 's\n' > "$case_dir/input"
run 1
grep -qF 'Hibernação configurada' "$case_dir/output" || fail "não mostrou o motivo do bloqueio"
! grep -qF '[s/N]' "$case_dir/output" || fail "ofereceu uma troca proibida"
assert_no_file
assert_no_swap_commands

setup tamanho-recomendado-ja-adequado
set_existing_file
truncate -s 3G -- "$SWAP_FILE"
printf '%s 3221221376 5\n' "$SWAP_FILE" > "$active"
fixture_interactive=true
run 0
grep -qF 'Tamanho adequado. O swap existente será mantido' "$case_dir/output" || fail "não explicou que o tamanho já é adequado"
! grep -qF '[s/N]' "$case_dir/output" || fail "solicitou troca com tamanho adequado"
assert_no_swap_commands

setup redimensionamento-interativo-menor
set_existing_file
fixture_interactive=true
printf 's\n' > "$case_dir/input"
run 0
grep -qF 'Deseja redimensionar o swap existente? [s/N]' "$case_dir/output" || fail "não pediu confirmação para aumentar"
grep -qF "$SWAP_FILE 3221221376 5" "$active" || fail "não aumentou para a referência"

setup redimensionamento-interativo-maior-cancelado
set_existing_file
truncate -s 4G -- "$SWAP_FILE"
printf '%s 4294963200 5\n' "$SWAP_FILE" > "$active"
fixture_interactive=true
cp "$FSTAB" "$case_dir/original"
run 0
grep -qF "Redimensionamento de $SWAP_FILE: 4.00GiB para 3.00GiB." "$case_dir/output" || fail "não mostrou a redução antes de perguntar"
grep -qF 'Troca cancelada' "$case_dir/output" || fail "não informou o cancelamento"
[[ ! -e "$SYSCTL_FILE" ]] || fail "o cancelamento alterou sysctl"
assert_no_swap_commands
assert_no_fstab_write

setup redimensionamento-interativo-tamanho-explicito
set_existing_file
fixture_interactive=true
printf 's\n' > "$case_dir/input"
run 0 --size 16M
grep -qF 'Tamanho solicitado: 16.00MiB.' "$case_dir/output" || fail "não mostrou o tamanho explícito"
grep -qF 'Deseja redimensionar o swap existente? [s/N]' "$case_dir/output" || fail "não pediu confirmação para o tamanho explícito"
grep -qF "$SWAP_FILE 16773120 5" "$active" || fail "não aplicou o tamanho explícito"

setup redimensionamento-interativo-capacidade-inesperada
set_existing_file
fixture_interactive=true
first_target_capacity=1044480
cp "$FSTAB" "$case_dir/original"
printf 's\n' > "$case_dir/input"
run 1 --size 16M
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "aceitou capacidade diferente da proposta"
grep -qF "$SWAP_FILE 8384512 5" "$active" || fail "não restaurou o arquivo original após capacidade inesperada"
assert_no_fstab_write

setup confirmacao-sinalizador-sem-tamanho-preserva-alvo
set_existing_file
fixture_interactive=true
run 0 --replace-existing
assert_no_swap_commands

setup redimensionamento-interativo-autorizado-por-sinalizador
set_existing_file
fixture_interactive=true
run 0 --replace-existing --size 16M
! grep -qF '[s/N]' "$case_dir/output" || fail "pediu confirmação apesar da opção explícita"
grep -qF "$SWAP_FILE 16773120 5" "$active" || fail "não aplicou o tamanho explícito"

setup noauto-arquivo-ausente
printf '%s none swap sw,noauto 0 0\n' "$SWAP_FILE" >> "$FSTAB"
cp -- "$FSTAB" "$case_dir/original"
run 1 --size 8M
grep -q 'noauto' "$case_dir/output" || fail "faltou explicar o bloqueio por noauto"
assert_no_file
assert_no_swap_commands
assert_no_fstab_write
[[ ! -s "$active" && ! -e "$SYSCTL_FILE" ]] || fail "noauto não deveria mudar a configuração"

setup noauto-arquivo-inativo
set_existing_file
: > "$active"
sed -i 's/sw,pri=5/sw,noauto,pri=5/' "$FSTAB"
cp -- "$FSTAB" "$case_dir/original"
run 1
assert_no_swap_commands
assert_no_fstab_write
[[ -f "$SWAP_FILE" && ! -s "$active" && ! -e "$SYSCTL_FILE" ]] || fail "swap inativo deveria ser preservado"

setup noauto-arquivo-ativo
set_existing_file
sed -i 's/sw,pri=5/sw,noauto,pri=5/' "$FSTAB"
cp -- "$FSTAB" "$case_dir/original"
cp -- "$active" "$case_dir/active.before"
run 0 --size 8M
assert_no_swap_commands
assert_no_fstab_write
cmp -s -- "$active" "$case_dir/active.before" || fail "swap já ativo deveria ser preservado"

setup migracao-explicita
set_lvs
cp "$FSTAB" "$case_dir/original"
run 0 --size 8M --replace-existing
[[ "$(grep -n '^on ' "$trace" | cut -d: -f1)" -lt "$(grep -n '^off ' "$trace" | cut -d: -f1)" ]] || fail "ordem de ativação"
! grep -q '^UUID=lv ' "$FSTAB" || fail "fstab ainda contém LV"
grep -qF "$SWAP_FILE 8384512 " "$active" || fail "arquivo não ativo"
[[ -e "$lv" ]] || fail "dispositivo original removido"
backups=("$FSTAB".backup.*)
if (( ${#backups[@]} != 1 )) || ! cmp -s "${backups[0]}" "$case_dir/original"; then
  fail "backup do fstab incorreto"
fi
[[ "$(command findmnt --fstab --tab-file "$FSTAB" --types swap --noheadings --output SOURCE)" == "$SWAP_FILE" ]] ||
  fail "findmnt não encontrou apenas o alvo no fstab gerado"

setup migracao-explicita-com-capacidade-menor
set_lvs
cp "$FSTAB" "$case_dir/original"
first_target_capacity=1044480
run 1 --size 8M --replace-existing
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "não diagnosticou divergência na migração explícita"
! grep -qxF "off $lv" "$trace" || fail "desativou o LV antes de validar a capacidade"
assert_old
assert_no_file
assert_no_fstab_write

setup migracao-capacidade-muda-apos-desativacao
set_lvs
cp "$FSTAB" "$case_dir/original"
target_capacity_after_off=1044480
run 1 --size 8M --replace-existing
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "não conferiu a capacidade no inventário final"
grep -qxF "off $lv" "$trace" || fail "a simulação não chegou a desativar o LV"
grep -qxF "$lv 1073737728 7" "$active" || fail "não restaurou o LV com sua prioridade"
assert_no_file
assert_no_fstab_write

setup migracao-com-alvo-inativo-de-capacidade-menor
set_existing_file
set_lvs
cp "$FSTAB" "$case_dir/original"
first_target_capacity=1044480
run 1 --replace-existing
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "não validou o alvo reaproveitado"
! grep -qxF "off $lv" "$trace" || fail "desativou o LV antigo"
! grep -qF "$SWAP_FILE " "$active" || fail "o alvo antes inativo continuou ativo"
[[ "$(stat -c %s -- "$SWAP_FILE")" == 8388608 ]] || fail "removeu ou alterou o alvo preexistente"
assert_old
assert_no_fstab_write

setup migracao-reaproveita-capacidade-util-do-alvo-ativo
set_existing_file
set_lvs
printf '%s 1044480 5\n' "$SWAP_FILE" >> "$active"
run 0 --replace-existing
! grep -q '^fallocate ' "$trace" || fail "recriou o alvo reaproveitado"
[[ "$(cat -- "$active")" == "$SWAP_FILE 1044480 5" ]] || fail "alterou o tamanho útil do alvo"

setup migracao-falha-ativacao
set_lvs
fail_on=$SWAP_FILE
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
assert_old
assert_no_file
assert_no_fstab_write
! grep -q '^off ' "$trace" || fail "swap antigo foi desativado"

setup migracao-falha-segundo-swapoff
set_lvs two
fail_off=$lv2
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
assert_old
grep -qF "on --priority 7 -- $lv" "$trace" || fail "prioridade do LV não restaurada"
grep -qF "$lv2 " "$active" || fail "segundo LV não está ativo"
assert_no_file
assert_no_fstab_write

setup migracao-falha-rollback
set_lvs two
fail_off=$lv2
fail_restore=$lv
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
grep -qF "$SWAP_FILE 8384512 " "$active" || fail "novo swap deveria permanecer ativo"
assert_no_fstab_write
grep -qi 'rollback incompleto' "$case_dir/output" || fail "falta aviso de recuperação"

setup migracao-falha-gravacao-do-fstab
set_lvs
fail_fstab_move=true
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
assert_old
assert_no_file
assert_no_fstab_write

setup migracao-inventario-indisponivel-no-rollback
set_lvs two
fail_off=$lv2
fail_show_after_off=true
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
grep -qF "$SWAP_FILE 8384512 " "$active" || fail "não deve remover swap de estado não verificável"
assert_no_fstab_write
grep -qi 'rollback incompleto' "$case_dir/output" || fail "falta aviso de recuperação"

setup inventario-falha
set_lvs
fail_show=true
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
assert_no_swap_commands
assert_no_fstab_write

setup migracao-criptografada
set_lvs
fake_crypt=true
run 1 --size 8M --replace-existing
assert_no_swap_commands

setup migracao-com-hibernacao
set_lvs
mkdir -p "$INITRAMFS_DIR/conf.d"
printf 'RESUME=UUID=lv\n' > "$INITRAMFS_DIR/conf.d/resume"
run 1 --size 8M --replace-existing
assert_no_swap_commands

setup migracao-unidade-independente
set_lvs
mkdir -p "$SYSTEMD_DIR"
fake_units='dev-vg-swap.swap enabled enabled'
run 1 --size 8M --replace-existing
assert_no_swap_commands

setup migracao-unidade-do-fstab
set_lvs
mkdir -p "$SYSTEMD_DIR"
fake_units='dev-vg-swap.swap generated -'
fake_native_path=$FSTAB
run 0 --size 8M --replace-existing
grep -qx 'systemctl daemon-reload' "$trace" || fail "faltou recarregar o systemd"

setup sem-espaco-reutiliza-mesmo-tamanho
set_existing_file
cp "$FSTAB" "$case_dir/original"
alloc=0
run 0 --size 8M
assert_no_swap_commands
assert_no_fstab_write

setup sem-espaco-preserva-tamanho-automatico
set_existing_file
alloc=0
run 0
assert_no_swap_commands

setup reativacao-sem-tamanho-preserva-area-existente
set_existing_file
: > "$active"
first_target_capacity=1044480
run 0
grep -qxF "$SWAP_FILE 1044480 5" "$active" || fail "não reaproveitou a área de swap existente"
! grep -q '^fallocate ' "$trace" || fail "recriou sem solicitação de tamanho"

setup reativacao-com-tamanho-explicito-e-capacidade-menor
set_existing_file
: > "$active"
cp "$FSTAB" "$case_dir/original"
first_target_capacity=1044480
run 1 --size 8M
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "não validou o tamanho explicitamente solicitado"
[[ -f "$SWAP_FILE" && ! -s "$active" ]] || fail "não restaurou o estado inativo do alvo"
assert_no_fstab_write

setup swapoff-redimensionamento-memoria-insuficiente
set_existing_file
printf 'MemTotal: 2000000 kB\nMemAvailable: 1024 kB\n' > "$MEMINFO"
printf '%s 4194304\n' "$SWAP_FILE" > "$usage"
cp "$FSTAB" "$case_dir/original"
run 1 --size 16M
grep -qF 'capacidade estimada insuficiente' "$case_dir/output" || fail "não explicou o bloqueio"
! grep -qxF "off $SWAP_FILE" "$trace" || fail "chamou swapoff com capacidade insuficiente"
grep -qxF "$SWAP_FILE 8384512 5" "$active" || fail "não preservou o swap ativo"
[[ "$(stat -c %s -- "$SWAP_FILE")" == 8388608 ]] || fail "alterou o arquivo antigo"
assert_no_fstab_write

setup swapoff-redimensionamento-com-ram-suficiente
set_existing_file
printf 'MemTotal: 2000000 kB\nMemAvailable: 4096 kB\n' > "$MEMINFO"
printf '%s 4194304\n' "$SWAP_FILE" > "$usage"
run 0 --size 16M
grep -qxF "off $SWAP_FILE" "$trace" || fail "bloqueou desativação com RAM suficiente"
grep -qxF "$SWAP_FILE 16773120 5" "$active" || fail "não redimensionou o swap"

setup swapoff-sem-uso-dispensa-memavailable
set_existing_file
printf 'MemTotal: 2000000 kB\n' > "$MEMINFO"
run 0 --size 16M
grep -qxF "off $SWAP_FILE" "$trace" || fail "bloqueou desativação de swap sem uso"

setup swapoff-sem-memavailable-com-swap-ocupado
set_existing_file
printf 'MemTotal: 2000000 kB\n' > "$MEMINFO"
printf '%s 4194304\n' "$SWAP_FILE" > "$usage"
run 1 --size 16M
grep -qF 'não foi possível obter MemAvailable' "$case_dir/output" || fail "não explicou que a RAM disponível é desconhecida"
! grep -q '^off ' "$trace" || fail "desativou sem conhecer MemAvailable"

setup swapoff-uso-indisponivel
set_existing_file
fail_usage=true
run 1 --size 16M
grep -qF 'não foi possível consultar o uso dos swaps ativos' "$case_dir/output" || fail "não explicou falha no inventário de uso"
! grep -q '^off ' "$trace" || fail "desativou sem validar o uso"

setup swapoff-uso-invalido
set_existing_file
printf '%s 8384513\n' "$SWAP_FILE" > "$usage"
run 1 --size 16M
grep -qF 'dados de uso de swap inválidos' "$case_dir/output" || fail "não rejeitou uso maior que a capacidade"
! grep -q '^off ' "$trace" || fail "desativou com dados de uso inválidos"

setup swapoff-migracao-conta-o-novo-swap
set_lvs
printf 'MemTotal: 2000000 kB\nMemAvailable: 1024 kB\n' > "$MEMINFO"
printf '%s 9433088\n' "$lv" > "$usage"
run 0 --size 8M --replace-existing
grep -qxF "off $lv" "$trace" || fail "não contou o novo swap na capacidade disponível"
grep -qF "$SWAP_FILE 8384512 " "$active" || fail "não deixou o novo swap ativo"

setup swapoff-nao-conta-espaco-ocupado-nos-demais
set_lvs two
printf 'MemTotal: 2000000 kB\nMemAvailable: 1024 kB\n' > "$MEMINFO"
printf '%s 10485760\n%s 1073737728\n' "$lv" "$lv2" > "$usage"
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
grep -qF 'RAM disponível: 1024 KiB; livre contabilizado nos outros swaps: 8188 KiB.' "$case_dir/output" || fail "calculou incorretamente a capacidade"
! grep -qxF "off $lv" "$trace" || fail "contou a área ocupada no outro swap como livre"
assert_old
grep -qxF "$lv2 1073737728 8" "$active" || fail "não preservou o segundo swap"
assert_no_file
assert_no_fstab_write

setup swapoff-nao-conta-capacidade-logica-do-zram
set_lvs two
fake_zram_backend=$lv2
printf 'MemTotal: 2000000 kB\nMemAvailable: 1024 kB\n' > "$MEMINFO"
printf '%s 16777216\n' "$lv" > "$usage"
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
grep -qF 'capacidade estimada insuficiente' "$case_dir/output" || fail "contou zram como capacidade independente da RAM"
! grep -qxF "off $lv" "$trace" || fail "desativou o LV com crédito indevido de zram"
assert_old
assert_no_fstab_write

setup swapoff-nao-conta-dispositivo-nao-identificado
set_lvs two
fail_block_identification=$lv2
printf 'MemTotal: 2000000 kB\nMemAvailable: 1024 kB\n' > "$MEMINFO"
printf '%s 16777216\n' "$lv" > "$usage"
run 1 --size 8M --replace-existing
grep -qF 'capacidade estimada insuficiente' "$case_dir/output" || fail "contou área de dispositivo não identificado"
! grep -qxF "off $lv" "$trace" || fail "desativou o LV com capacidade não verificável"
assert_old

setup swapoff-zram-nao-bloqueia-quando-ha-ram-suficiente
set_lvs two
fake_zram_backend=$lv2
printf 'MemTotal: 2000000 kB\nMemAvailable: 16384 kB\n' > "$MEMINFO"
printf '%s 16777216\n' "$lv" > "$usage"
run 0 --size 8M --replace-existing
grep -qxF "off $lv" "$trace" || fail "bloqueou desativação que cabe na RAM"
grep -qxF "off $lv2" "$trace" || fail "não retirou o segundo swap"

setup swapoff-uso-varia-com-capacidade-suficiente
set_lvs
fixture_interactive=true
printf 's\n' > "$case_dir/input"
printf 'MemTotal: 2000000 kB\nMemAvailable: 1024 kB\n' > "$MEMINFO"
lv_used_on_confirmation=4194304
run 0 --size 8M
grep -qF '[s/N]' "$case_dir/output" || fail "não passou pela confirmação"
grep -qxF "off $lv" "$trace" || fail "cancelou após uma variação normal no uso"

setup swapoff-uso-atual-pode-bloquear-apos-confirmacao
set_lvs
fixture_interactive=true
printf 's\n' > "$case_dir/input"
printf 'MemTotal: 2000000 kB\nMemAvailable: 1024 kB\n' > "$MEMINFO"
lv_used_on_confirmation=16777216
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M
grep -qF '[s/N]' "$case_dir/output" || fail "não passou pela confirmação"
! grep -qF 'Os swaps ativos mudaram durante a confirmação' "$case_dir/output" ||
  fail "tratou ocupação como mudança na configuração"
grep -qF 'capacidade estimada insuficiente para liberar 16384 KiB' "$case_dir/output" ||
  fail "não considerou o uso medido após a confirmação"
! grep -qxF "off $lv" "$trace" || fail "usou o valor anterior à confirmação"
assert_old
assert_no_fstab_write

setup swapoff-reavalia-antes-do-segundo-swap
set_lvs two
printf 'MemTotal: 2000000 kB\nMemAvailable: 0 kB\n' > "$MEMINFO"
printf '%s 8384512\n%s 7340032\n' "$lv" "$lv2" > "$usage"
target_used_after_off=8384512
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --replace-existing
grep -qxF "off $lv" "$trace" || fail "não permitiu desativar o primeiro swap"
! grep -qxF "off $lv2" "$trace" || fail "não reavaliou a capacidade antes da segunda desativação"
grep -qF "Desativação de $lv2 cancelada: capacidade estimada insuficiente" "$case_dir/output" || fail "não explicou o bloqueio do segundo swap"
grep -qxF "$lv 1073737728 7" "$active" || fail "não restaurou o primeiro swap com sua prioridade"
grep -qxF "$lv2 1073737728 8" "$active" || fail "não preservou o segundo swap"
assert_no_file
assert_no_fstab_write

setup swapoff-rollback-preserva-novo-swap-em-uso
printf 'MemTotal: 2000000 kB\nMemAvailable: 0 kB\n' > "$MEMINFO"
printf '%s 4194304\n' "$SWAP_FILE" > "$usage"
fail_fstab_move=true
cp "$FSTAB" "$case_dir/original"
run 1 --size 8M --tune
grep -qF 'capacidade estimada insuficiente' "$case_dir/output" || fail "não protegeu o swap na recuperação"
grep -qF 'Rollback incompleto' "$case_dir/output" || fail "não avisou que o novo swap foi preservado"
! grep -q '^off ' "$trace" || fail "tentou desativar durante rollback sem capacidade"
grep -qF "$SWAP_FILE 8384512 " "$active" || fail "não preservou o novo swap ativo"
[[ -f "$SWAP_FILE" && ! -e "$SYSCTL_FILE" ]] || fail "removeu o swap ativo ou persistiu ajustes"
! grep -q '^sysctl ' "$trace" || fail "aplicou ajustes após falha no provisionamento"
assert_no_fstab_write

setup swapfile-redimensionado
set_existing_file
run 0 --size 16M
grep -qF "$SWAP_FILE 16773120 5" "$active" || fail "swap maior não foi ativado com prioridade original"

setup swapfile-redimensionado-com-capacidade-menor
set_existing_file
cp "$FSTAB" "$case_dir/original"
first_target_capacity=1044480
run 1 --size 16M
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "não detectou divergência no redimensionamento sem terminal"
grep -qxF "$SWAP_FILE 8384512 5" "$active" || fail "não restaurou o swap anterior com sua prioridade"
[[ "$(stat -c %s -- "$SWAP_FILE")" == 8388608 ]] || fail "não restaurou o arquivo de 8 MiB"
assert_no_fstab_write

setup swapfile-rollback
set_existing_file
fail_on=$SWAP_FILE
cp "$FSTAB" "$case_dir/original"
run 1 --size 16M
grep -qF "$SWAP_FILE 8384512 5" "$active" || fail "arquivo anterior não voltou"
assert_no_fstab_write

setup arquivo-sem-assinatura-preservado
printf DADO > "$SWAP_FILE"
chmod 600 "$SWAP_FILE"
run 1 --size 8M
[[ "$(cat "$SWAP_FILE")" == DADO ]] || fail "arquivo original foi alterado"

setup btrfs-nocow
filesystem=btrfs
run 0 --size 8M
grep -q '^btrfs filesystem mkswapfile' "$trace" || fail "não chamou mkswapfile"
grep -q '^btrfs inspect-internal map-swapfile' "$trace" || fail "não verificou mapeamento"
! grep -q '^fallocate' "$trace" || fail "não pode usar fallocate genérico em btrfs"

setup fallback-holes
holes=true
run 0 --size 8M
grep -q '^dd ' "$trace" || fail "fallback não usado"

setup btrfs-falha-no-mapeamento
set_lvs
cp "$FSTAB" "$case_dir/original"
filesystem=btrfs
fail_btrfs_map=true
run 1 --size 8M --replace-existing
assert_old
assert_no_file
assert_no_fstab_write
assert_no_swap_commands

setup sysctl-anterior-intocado-sem-tune
set_existing_file
mkdir -p -- "${SYSCTL_FILE%/*}"
write_tuning_profile "$SYSCTL_FILE"
cp -- "$SYSCTL_FILE" "$case_dir/sysctl.original"
cp -- "$case_dir/etc/sysctl.conf" "$case_dir/legacy.original"
profile_id=$(stat -c '%d:%i:%a:%y:%z' -- "$SYSCTL_FILE")
run 0
cmp -s -- "$SYSCTL_FILE" "$case_dir/sysctl.original" || fail "perfil anterior foi alterado"
[[ $(stat -c '%d:%i:%a:%y:%z' -- "$SYSCTL_FILE") == "$profile_id" ]] || fail "perfil anterior foi regravado"
cmp -s -- "$case_dir/etc/sysctl.conf" "$case_dir/legacy.original" || fail "sysctl.conf foi modificado"
! grep -q '^sysctl ' "$trace" || fail "reaplicou o perfil anterior sem --tune"

setup sysctl-somente-com-tune
write_tuning_profile "$case_dir/sysctl.expected"
cp -- "$case_dir/etc/sysctl.conf" "$case_dir/legacy.original"
run 0 --size 8M --tune
cmp -s -- "$SYSCTL_FILE" "$case_dir/sysctl.expected" || fail "perfil não persistido"
grep -qxF "sysctl -p $SYSCTL_FILE" "$trace" || fail "perfil não aplicado"
cmp -s -- "$case_dir/etc/sysctl.conf" "$case_dir/legacy.original" || fail "sysctl.conf foi modificado"

setup sysctl-falha-no-kernel
fail_apply=true
run 0 --size 8M --tune
grep -q 'nem todos os ajustes' "$case_dir/output" || fail "sucesso parcial não reportado"
grep -qF "$SWAP_FILE 8384512 " "$active" || fail "falha no sysctl descartou o swap ativo"

setup sysctl-admin-preservado
mkdir -p "${SYSCTL_FILE%/*}"
printf 'vm.swappiness=99\n' > "$SYSCTL_FILE"
run 0 --size 8M --tune
grep -qF 'já existe com conteúdo diferente' "$case_dir/output" || fail "não avisou sobre a configuração do administrador"
grep -qx 'vm.swappiness=99' "$SYSCTL_FILE" || fail "configuração do administrador foi sobrescrita"
! grep -q '^sysctl ' "$trace" || fail "arquivo do administrador não deve ser aplicado automaticamente"

setup zfs-sem-autorizacao
filesystem=zfs
cp "$FSTAB" "$case_dir/original"
printf 's\n' > "$case_dir/input"
run 1 --size 8M
grep -qF 'pressão de memória' "$case_dir/output" || fail "não informou o risco do zvol"
grep -qF 'partição de swap fora do ZFS' "$case_dir/output" || fail "não recomendou a alternativa"
grep -qF -- '--allow-zvol-swap' "$case_dir/output" || fail "não explicou a autorização sem terminal"
! grep -qF '[s/N]' "$case_dir/output" || fail "pediu entrada sem terminal"
[[ ! -e "$zvol" && ! -e "$SYSCTL_FILE" ]] || fail "alterou a configuração sem autorização"
assert_no_swap_commands
assert_no_fstab_write

setup zfs-interativo-cancelado
filesystem=zfs
fixture_interactive=true
printf '\n' > "$case_dir/input"
cp "$FSTAB" "$case_dir/original"
run 0 --size 8M
grep -qF 'Deseja continuar com swap em zvol? [s/N]' "$case_dir/output" || fail "faltou a confirmação do risco"
grep -qF 'Troca cancelada' "$case_dir/output" || fail "não confirmou o cancelamento"
assert_no_swap_commands
assert_no_fstab_write
[[ ! -e "$zvol" && ! -e "$SYSCTL_FILE" ]] || fail "alterou a configuração após cancelar"

setup zfs-interativo-confirmado
filesystem=zfs
fixture_interactive=true
printf 's\n' > "$case_dir/input"
run 0 --size 8M
grep -qF 'Deseja continuar com swap em zvol? [s/N]' "$case_dir/output" || fail "criou sem pedir autorização"
grep -qxF "$zvol 8384512 -2" "$active" || fail "não ativou o zvol autorizado"

setup zfs-inativo-sem-autorizacao
filesystem=zfs
truncate -s 8M -- "$zvol"
printf '%s none swap sw,pri=5 0 0\n' "$zvol" >> "$FSTAB"
cp "$FSTAB" "$case_dir/original"
run 1
grep -qF 'swap em zvol exige --allow-zvol-swap' "$case_dir/output" || fail "não bloqueou a reativação sem autorização"
assert_no_swap_commands
assert_no_fstab_write
[[ -f "$zvol" && ! -e "$SYSCTL_FILE" ]] || fail "não preservou o zvol inativo"

setup zfs-inativo-com-autorizacao
filesystem=zfs
truncate -s 8M -- "$zvol"
printf '%s none swap sw,pri=5 0 0\n' "$zvol" >> "$FSTAB"
cp "$FSTAB" "$case_dir/original"
run 0 --allow-zvol-swap
grep -qF 'pressão de memória' "$case_dir/output" || fail "não informou o risco na reativação"
! grep -Eq '^zfs (create|destroy) ' "$trace" || fail "recriou o zvol existente"
grep -qxF "$zvol 8384512 5" "$active" || fail "não reativou o zvol com a prioridade configurada"
assert_no_fstab_write

setup zfs-ativo-preservado-sem-consentimento
filesystem=zfs
truncate -s 8M -- "$zvol"
printf '%s none swap sw,pri=5 0 0\n' "$zvol" >> "$FSTAB"
printf '%s 8384512 5\n' "$zvol" > "$active"
cp "$FSTAB" "$case_dir/original"
fixture_interactive=true
run 0
! grep -Eq 'pressão de memória|\[s/N\]' "$case_dir/output" || fail "pediu autorização para manter zvol ativo"
assert_no_swap_commands
assert_no_fstab_write
grep -qxF "$zvol 8384512 5" "$active" || fail "não preservou o zvol ativo"

setup zfs-ativo-com-swap-convencional
set_zvol_and_lv
cp "$FSTAB" "$case_dir/original"
fixture_interactive=true
run 0
awk '/pressão de memória/ { avisa=1 } /\[s\/N\]/ { perguntas++; if (!avisa) cedo=1 }
     END { exit(perguntas!=1 || cedo) }' "$case_dir/output" || fail "ofereceu retirar o swap convencional sem avisar do risco"
assert_no_swap_commands
assert_no_fstab_write
assert_old
grep -qxF "$zvol 8384512 5" "$active" || fail "não preservou o zvol ativo após cancelar"

setup zfs-ativo-migracao-confirmada
set_zvol_and_lv
zvol_inode=$(stat -c '%d:%i' -- "$zvol")
fixture_interactive=true
printf 's\n' > "$case_dir/input"
run 0
awk '/pressão de memória/ { avisa=1 } /\[s\/N\]/ { perguntas++; if (!avisa) cedo=1 }
     END { exit(perguntas!=1 || cedo) }' "$case_dir/output" || fail "a migração deve perguntar uma vez, após o aviso"
grep -qF 'o zvol será o único swap configurado' "$case_dir/output" || fail "não explicou a configuração resultante"
grep -qxF "off $lv" "$trace" || fail "não retirou o swap externo após confirmação"
! grep -Eq '^(on |zfs (create|destroy) )' "$trace" || fail "reativou ou recriou o zvol"
[[ "$(stat -c '%d:%i' -- "$zvol")" == "$zvol_inode" ]] || fail "mudou a identidade do zvol"
[[ "$(cat -- "$active")" == "$zvol 8384512 5" ]] || fail "não preservou somente o zvol com a mesma prioridade"
! grep -qF 'UUID=lv none swap' "$FSTAB" || fail "manteve o swap convencional no fstab"
grep -qxF "$zvol none swap sw,pri=5 0 0" "$FSTAB" || fail "alterou a configuração do zvol no fstab"

setup zfs-ativo-migracao-sem-autorizacao
set_zvol_and_lv
cp "$FSTAB" "$case_dir/original"
run 1 --replace-existing
grep -qF 'swap em zvol exige --allow-zvol-swap' "$case_dir/output" || fail "tratou a migração como autorização do risco"
assert_no_swap_commands
assert_no_fstab_write
assert_old
grep -qxF "$zvol 8384512 5" "$active" || fail "não preservou o zvol"

setup zfs-ativo-migracao-nao-interativa-autorizada
set_zvol_and_lv
run 0 --replace-existing --allow-zvol-swap
grep -qF 'pressão de memória' "$case_dir/output" || fail "suprimiu o aviso após a autorização explícita"
! grep -qF '[s/N]' "$case_dir/output" || fail "perguntou no modo não interativo"
! grep -Eq '^(on |zfs (create|destroy) )' "$trace" || fail "reativou ou recriou o zvol"
[[ "$(cat -- "$active")" == "$zvol 8384512 5" ]] || fail "não manteve apenas o zvol ativo"

setup zfs-ativo-com-swap-convencional-inativo
set_zvol_and_lv
printf '%s 8384512 5\n' "$zvol" > "$active"
cp "$FSTAB" "$case_dir/original"
run 1 --replace-existing
grep -qF 'swap em zvol exige --allow-zvol-swap' "$case_dir/output" || fail "removeu a alternativa persistente sem autorização"
assert_no_swap_commands
assert_no_fstab_write

setup zfs-migracao-sem-autorizacao-do-zvol
filesystem=zfs
set_lvs
cp "$FSTAB" "$case_dir/original"
run 1 --replace-existing --size 8M
grep -qF 'swap em zvol exige --allow-zvol-swap' "$case_dir/output" || fail "tratou --replace-existing como autorização do risco"
assert_no_swap_commands
assert_no_fstab_write
assert_old

setup zfs-autorizacao-do-zvol-nao-autoriza-migracao
filesystem=zfs
set_lvs
cp "$FSTAB" "$case_dir/original"
run 0 --allow-zvol-swap --size 8M
assert_no_swap_commands
assert_no_fstab_write
assert_old

setup zfs-migracao-nao-interativa-autorizada
filesystem=zfs
set_lvs
run 0 --replace-existing --allow-zvol-swap --size 8M
grep -qF 'pressão de memória' "$case_dir/output" || fail "suprimiu o aviso na migração sem terminal"
grep -qxF "$zvol 8384512 -2" "$active" || fail "não migrou para o zvol autorizado"
! grep -qF "$lv " "$active" || fail "LV anterior continua ativo"

for modo in interativo substituicao-explicita; do
  setup "zfs-migracao-$modo"
  filesystem=zfs
  set_lvs
  fixture_interactive=true
  printf 's\n' > "$case_dir/input"
  args=(--size 8M)
  if [[ "$modo" == substituicao-explicita ]]; then args+=(--replace-existing); fi
  run 0 "${args[@]}"
  awk '/pressão de memória/ { avisa=1 } /\[s\/N\]/ { perguntas++; if (!avisa) cedo=1 }
       END { exit(perguntas!=1 || cedo) }' "$case_dir/output" || fail "a migração deve perguntar uma vez, após o aviso"
  grep -qxF "$zvol 8384512 -2" "$active" || fail "não migrou para o zvol após confirmação"
  on_line=$(grep -n '^on ' "$trace" | cut -d: -f1)
  off_line=$(grep -n '^off ' "$trace" | cut -d: -f1)
  (( on_line < off_line )) || fail "desligou o LV antes de ativar o zvol"
done

setup zfs-colisao
filesystem=zfs
touch "$case_dir/collision"
run 1 --size 8M
! grep -q '^zfs destroy ' "$trace" || fail "tentou destruir dataset preexistente"

setup zfs-falha-no-create
filesystem=zfs
create_race=true
run 1 --size 8M --allow-zvol-swap
[[ -e "$zvol" ]] || fail "removeu volume incerto"
! grep -q '^zfs destroy ' "$trace" || fail "tentou destruir volume não confirmado"

setup zfs-cria-e-ativa
filesystem=zfs
run 0 --size 8M --allow-zvol-swap
grep -qF 'pressão de memória' "$case_dir/output" || fail "suprimiu o aviso após a autorização explícita"
! grep -qF '[s/N]' "$case_dir/output" || fail "pediu entrada sem terminal"
grep -qF "$zvol 8384512 " "$active" || fail "não ativou zvol"
grep -qF "$zvol none swap" "$FSTAB" || fail "não persistiu zvol"

setup zfs-capacidade-ativa-menor
filesystem=zfs
cp "$FSTAB" "$case_dir/original"
first_target_capacity=1044480
run 1 --size 8M --allow-zvol-swap
grep -qF 'capacidade diferente da planejada' "$case_dir/output" || fail "não validou o tamanho ativo do zvol"
grep -qxF "off $zvol" "$trace" || fail "não desativou o zvol criado"
grep -qxF 'zfs destroy rpool/swap' "$trace" || fail "não limpou o zvol criado"
[[ ! -e "$zvol" && ! -s "$active" ]] || fail "o zvol incompleto foi mantido"
assert_no_fstab_write

setup zfs-limpeza-so-do-zvol-novo
filesystem=zfs
fail_zvol_format=true
run 1 --size 8M --allow-zvol-swap
grep -qx 'zfs destroy rpool/swap' "$trace" || fail "limpeza do volume próprio não ocorreu"
[[ ! -e "$zvol" ]] || fail "zvol incompleto persistiu"

setup zfs-nao-redimensiona
filesystem=zfs
truncate -s 8M "$zvol"
printf '%s 8384512 5\n' "$zvol" > "$active"
run 1 --size 16M
! grep -Eq '^(off |zfs destroy )' "$trace" || fail "tocou no zvol ativo"

setup zfs-identidade-alterada
filesystem=zfs
fail_zvol_format=true
change_guid=true
run 1 --size 8M --allow-zvol-swap
[[ -e "$zvol" ]] || fail "removeu volume com identidade diferente"
! grep -q '^zfs destroy ' "$trace" || fail "tentou destruir volume com identidade diferente"

for size in 0G 99999999999999999999999M '1;reboot' 8; do
  setup "argumento-invalido-${size//[^[:alnum:]]/}"
  run 1 --size "$size"
  [[ ! -s "$trace" ]] || fail "argumento inválido chegou a executar comandos"
done
setup argumento-ausente
run 1 --size
[[ ! -s "$trace" ]] || fail "argumento ausente chegou a executar comandos"

setup dry-run-criacao-automatica
printf 'MemTotal: 8388608 kB\n' > "$MEMINFO"
run_dry 0
grep -qF 'Backend: swapfile (ext4)' "$case_dir/output" || fail "backend incorreto"
grep -qF 'Tamanho planejado: 6.00GiB' "$case_dir/output" || fail "não usou o tamanho automático"
grep -qF "Criar e inicializar o arquivo $SWAP_FILE" "$case_dir/output" || fail "não mostrou a criação"
grep -qF "  $SWAP_FILE none swap sw 0 0" "$case_dir/output" || fail "não mostrou a entrada planejada"
grep -qF 'Manter os ajustes de memória virtual' "$case_dir/output" || fail "não informou que o sysctl seria preservado"

setup dry-run-tune-com-lock-ocupado
mkdir -p "$SYSTEMD_DIR"
printf 'registro anterior\n' > "$LOG_FILE"
exec 8>"$LOCK_FILE"
flock -n 8
run_dry 0 --size 8M --tune
exec 8>&-
grep -qF "Criar $SYSCTL_FILE" "$case_dir/output" || fail "não mostrou a criação do perfil"
grep -qx 'vm.swappiness = 10' "$case_dir/output" || fail "não mostrou os valores do perfil"
grep -qF 'Recarregar as unidades do systemd' "$case_dir/output" || fail "omitiu o recarregamento planejado"

for profile in identico personalizado link; do
  setup "dry-run-tune-$profile"
  set_existing_file
  mkdir -p -- "${SYSCTL_FILE%/*}"
  case "$profile" in
    identico) write_tuning_profile "$SYSCTL_FILE" ;;
    personalizado) printf 'vm.swappiness = 42\n' > "$SYSCTL_FILE" ;;
    link) ln -s -- "$case_dir/etc/sysctl.conf" "$SYSCTL_FILE" ;;
  esac
  run_dry 0 --tune
  grep -qF "Manter $FSTAB sem alterações" "$case_dir/output" || fail "planejou regravar um fstab adequado"
  case "$profile" in
    identico) grep -qF "Reutilizar $SYSCTL_FILE" "$case_dir/output" || fail "omitiu a reaplicação do perfil" ;;
    personalizado) grep -qF 'já existe com conteúdo diferente' "$case_dir/output" || fail "não preservou o perfil personalizado" ;;
    link) grep -qF 'não é um arquivo regular' "$case_dir/output" || fail "não preservou o link de sysctl" ;;
  esac
done

setup dry-run-migracao-e-fstab
set_existing_file
printf 'UUID=lv none swap sw,pri=7 0 0\n%s none swap sw,pri=2 0 0\n' "$SWAP_FILE" >> "$FSTAB"
printf '%s 1073737728 7\n' "$lv" >> "$active"
fixture_interactive=true
printf 's\n' > "$case_dir/input"
run_dry 0 --size 8M
grep -qx 'findfs dry UUID=lv' "$trace" || fail "não resolveu o UUID com cache e uevent desativados"
grep -qF 'Confirmação necessária na execução real: Deseja substituir' "$case_dir/output" || fail "não sinalizou a confirmação"
grep -qF "Desativar $lv após verificar o alvo" "$case_dir/output" || fail "não mostrou o LV a desativar"
planned_entries=$(awk '/Entradas de swap resultantes:/{found=1;next} found && /^  /{print substr($0,3);next} found{exit}' "$case_dir/output")
[[ "$planned_entries" == "$SWAP_FILE none swap sw,pri=5 0 0" ]] || fail "plano não preservou opções do alvo ou não removeu duplicatas"
run 0 --size 8M > /dev/null
[[ $(awk '$1 !~ /^#/ && $3 == "swap"' "$FSTAB") == "$planned_entries" ]] || fail "o fstab aplicado divergiu do plano"

setup dry-run-migracao-sem-autorizacao
set_lvs
run_dry 0 --size 8M --tune
grep -qF 'Nenhuma alteração planejada sem autorização de migração' "$case_dir/output" || fail "simulou migração sem autorização"
! grep -qF "$SYSCTL_FILE" "$case_dir/output" || fail "simulou tuning em operação preservada"

setup dry-run-redimensionamento
set_existing_file
fixture_interactive=true
fail_usage=true
run_dry 0 --size 16M
grep -qF 'Tamanho planejado: 16.00MiB' "$case_dir/output" || fail "omitiu o novo tamanho"
grep -qF 'Confirmação necessária na execução real: Deseja redimensionar' "$case_dir/output" || fail "não indicou que o redimensionamento depende de confirmação"
grep -qF "Desativar $SWAP_FILE antes de ativar o novo arquivo" "$case_dir/output" || fail "não mostrou a ordem do redimensionamento"
grep -qF 'antes de cada swapoff' "$case_dir/output" || fail "não explicou quando a memória é revalidada"
! grep -qx usage "$trace" || fail "tentou prever o resultado da checagem de memória"

setup dry-run-btrfs-nocow
filesystem=btrfs
run_dry 0 --size 8M
grep -qF 'Backend: swapfile (btrfs)' "$case_dir/output" || fail "não identificou Btrfs"
grep -qF 'NOCOW e verificar seu mapeamento' "$case_dir/output" || fail "omitiu a verificação exclusiva da execução real"

setup dry-run-zfs-sem-autorizacao
filesystem=zfs
run_dry 1 --size 8M
grep -qF 'Backend: zvol (zfs)' "$case_dir/output" || fail "não identificou o backend zvol"
grep -qF 'Criar e inicializar o zvol rpool/swap' "$case_dir/output" || fail "não mostrou o plano do zvol"
grep -qF 'pressão de memória' "$case_dir/output" || fail "ocultou o risco de ZFS"
grep -qF 'exige --allow-zvol-swap' "$case_dir/output" || fail "não bloqueou zvol sem autorização"

setup dry-run-zfs-com-autorizacao
filesystem=zfs
run_dry 0 --size 8M --allow-zvol-swap
grep -qF "  $zvol none swap sw 0 0" "$case_dir/output" || fail "não mostrou a persistência do zvol"

setup dry-run-zfs-confirmacao-pendente
filesystem=zfs
fixture_interactive=true
run_dry 0 --size 8M
grep -qF 'Confirmação necessária na execução real: Deseja continuar com swap em zvol?' "$case_dir/output" || fail "presumiu autorização para o zvol"

setup dry-run-zfs-migracao-confirmacao-pendente
set_zvol_and_lv
fixture_interactive=true
run_dry 0
[[ $(grep -Fc 'Confirmação necessária na execução real:' "$case_dir/output") == 1 ]] || fail "não indicou uma confirmação única"
grep -qF 'A confirmação da migração também inclui a aceitação do risco de usar swap em zvol' "$case_dir/output" || fail "omitiu o risco do zvol na confirmação da migração"

setup dry-run-zfs-migracao-sem-aceitar-risco
set_zvol_and_lv
run_dry 1 --replace-existing
grep -qF 'Plano bloqueado sem --allow-zvol-swap' "$case_dir/output" || fail "tratou --replace-existing como aceitação do risco"

setup dry-run-noauto
printf '%s none swap sw,noauto 0 0\n' "$SWAP_FILE" >> "$FSTAB"
run_dry 1 --size 8M
grep -qF 'inativo e tem noauto' "$case_dir/output" || fail "ignorou a proteção contra noauto"

setup dry-run-espaco-insuficiente
alloc=0
run_dry 1 --size 8M
grep -qF 'Espaço insuficiente' "$case_dir/output" || fail "não verificou o espaço antecipadamente"

setup dry-run-hibernacao
set_lvs
printf 'quiet resume=UUID=lv\n' > "$CMDLINE"
run_dry 1 --replace-existing --size 8M
grep -qF 'Hibernação configurada no boot' "$case_dir/output" || fail "ignorou a proteção à hibernação"

printf '\nTodos os cenários de regressão passaram.\n'
