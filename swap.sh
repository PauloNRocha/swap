#!/bin/bash
set -euo pipefail

SCRIPT_VERSION=1.7.0
LOG_FILE="/var/log/swap_script.log"
FSTAB="/etc/fstab"
SYSCTL_FILE="/etc/sysctl.d/90-swap-script.conf"
SWAP_FILE="/swapfile"
ZVOL_DIR="/dev/zvol"
LOCK_FILE="/run/swap-script.lock"
CRYPTTAB="/etc/crypttab"
CMDLINE="/proc/cmdline"
INITRAMFS_DIR="/etc/initramfs-tools"
SYSTEMD_DIR="/run/systemd/system"
MEMINFO="/proc/meminfo"
GREEN='\e[32m'
NC='\e[0m'

log_msg() {
  local color=$1
  shift
  local code=
  case "$color" in
    red) code=31 ;;
    green) code=32 ;;
    yellow) code=33 ;;
    blue) code=34 ;;
  esac
  if [[ -t 1 && -z "${NO_COLOR-}" && -n "$code" ]]; then
    printf '\e[%sm%s\e[0m\n' "$code" "$*"
  else
    printf '%s\n' "$*"
  fi
  if [[ "${log_enabled:-false}" == true ]]; then
    printf '[%s] [%s] %s\n' "$(date '+%F %T')" "$color" "$*" >> "$LOG_FILE" || :
  fi
}

error_exit() {
  log_msg red "ERRO: $*" >&2
  exit 1
}

# Função para exibir o banner inicial
exibir_banner() {
  echo -e "${GREEN}"
  cat <<EOF
███████╗██╗    ██╗ █████╗ ██████╗
██╔════╝██║    ██║██╔══██╗██╔══██╗
███████╗██║ █╗ ██║███████║██████╔╝
╚════██║██║███╗██║██╔══██║██╔═══╝
███████║╚███╔███╔╝██║  ██║██║
╚══════╝ ╚══╝╚══╝ ╚═╝  ╚═╝╚═╝
EOF
  echo -e "${NC}"
  log_msg green "Script de configuração de SWAP versão ${SCRIPT_VERSION}"
  log_msg green "Desenvolvido por Codex (OpenAI), com direção e testes de Paulo Rocha"
}

exibir_ajuda() {
  cat <<EOF_HELP
Uso: $0 [opções]
  --size <tamanho>     Define o tamanho (ex.: 2G, 512M).
  --replace-existing  Autoriza migrar swaps do /etc/fstab sem confirmação.
                      Com --size, também autoriza redimensionar o alvo sem perguntar.
  --allow-zvol-swap   Aceita o risco de criar, ativar ou migrar para swap em zvol.
                      Sem terminal, é exigido para essas operações.
  --tune              Aplica os ajustes opcionais de memória virtual.
  --dry-run           Mostra o plano sem aplicar mudanças ou pedir confirmação.
  --help              Exibe esta ajuda.
EOF_HELP
}

require_root() {
  [[ "$EUID" == 0 ]] || error_exit "Este script deve ser executado como root (use sudo)."
}

check_command() {
  command -v "$1" >/dev/null 2>&1 || error_exit "Comando '$1' não encontrado."
}

parse_size_to_bytes() {
  local input=$1 digits unit max
  [[ "$input" =~ ^0*([1-9][0-9]*)([MmGg])$ ]] || return 1
  digits=${BASH_REMATCH[1]}
  case "${BASH_REMATCH[2]}" in
    g|G) unit=$((1024 ** 3)) ;;
    m|M) unit=$((1024 ** 2)) ;;
  esac
  # Mantém espaço para a margem de disco e evita overflow da aritmética do Bash.
  max=$(( (1 << 50) / unit ))
  (( ${#digits} <= ${#max} && digits <= max )) || return 1
  printf '%s\n' "$(( digits * unit ))"
}

automatic_size() {
  local ram=$1
  if   (( ram <= 512 ));   then echo 1G
  elif (( ram <= 1024 ));  then echo 2G
  elif (( ram <= 2048 ));  then echo 3G
  elif (( ram <= 4096 ));  then echo 4G
  elif (( ram <= 8192 ));  then echo 6G
  elif (( ram <= 16384 )); then echo 8G
  else echo 16G
  fi
}

recommended_size() {
  local ram_kb
  ram_kb=$(awk '$1 == "MemTotal:" {print $2; exit}' "$MEMINFO") || return 1
  [[ "$ram_kb" =~ ^[1-9][0-9]{0,12}$ ]] || return 1
  automatic_size "$((ram_kb / 1024))"
}

same_device() {
  [[ "$1" == "$2" || ( -n "$1" && -n "$2" && "$1" -ef "$2" ) ]]
}

resolve_source() {
  local source=$1 config=${BLKID_CONF:-/etc/blkid.conf}
  case "$source" in
    /*) printf '%s\n' "$source" ;;
    UUID=*|LABEL=*|PARTUUID=*|PARTLABEL=*)
      if [[ "${dry_run:-false}" == true ]]; then
        # A resolução de tags pode atualizar o cache ou notificar o udev.
        BLKID_FILE=/dev/null BLKID_CONF=/dev/fd/3 findfs "$source" 2>/dev/null 3< <(
          printf 'SEND_UEVENT=not\nCACHE_FILE=/dev/null\n'
          if [[ -f "$config" && -r "$config" ]]; then
            sed -nE 's/^[[:blank:]]*(EVALUATE=.*)/\1/p' "$config"
          fi
        )
      else
        findfs "$source" 2>/dev/null
      fi ;;
    *) return 1 ;;
  esac
}

read_active_swaps() {
  local table line device bytes priority extra
  table=$(LC_ALL=C swapon --show=NAME,SIZE,PRIO --bytes --raw --noheadings) || return 1
  active_devices=() active_sizes=() active_priorities=()
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    read -r device bytes priority extra <<< "$line"
    # Recusa formatos ambíguos sem interpretar escapes do nome como argumentos.
    [[ "$device" == /* && "$device" != *\\* && "$bytes" =~ ^[1-9][0-9]{0,17}$ &&
       "$priority" =~ ^-?[0-9]{1,5}$ && -z "$extra" ]] || return 1
    active_devices+=("$device")
    active_sizes+=("$bytes")
    active_priorities+=("$priority")
  done <<< "$table"
}

active_index() {
  local index
  for index in "${!active_devices[@]}"; do
    if same_device "${active_devices[index]}" "$1"; then
      printf '%s\n' "$index" || return 1
      # No trap EXIT, um return sem argumento pode herdar o status do trap.
      return 0
    fi
  done
  return 1
}

# O ponto final preserva as quebras de linha finais na substituição de comando.
read_fstab() {
  cat -- "$FSTAB" && printf .
}

analyze_fstab() {
  local line source _mount type options _rest device
  foreign_fstab=() foreign_fstab_devices=() foreign_fstab_options=()
  target_entries=() target_options=sw
  fstab_lines=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    fstab_lines+=("$line")
    [[ "$line" =~ ^[[:space:]]*($|\#) ]] && continue
    read -r source _mount type options _rest <<< "$line"
    [[ "$type" == swap ]] || continue
    device=
    if [[ "$source" != *\\* ]]; then
      device=$(resolve_source "$source") || device=
    fi
    if same_device "$device" "$target"; then
      if (( ${#target_entries[@]} == 0 )); then
        target_options=${options:-sw}
      fi
      target_entries+=("$(("${#fstab_lines[@]}" - 1))")
    else
      foreign_fstab+=("$source")
      foreign_fstab_devices+=("$device")
      foreign_fstab_options+=("${options:-sw}")
    fi
  done < <(printf '%s' "${original_fstab%.}")
}

is_block_device() {
  [[ -b "$1" ]]
}

swap_signature() {
  [[ "$(blkid -p -s TYPE -o value -- "$1")" == swap ]]
}

swap_capacity() {
  local path=$1 bytes index
  if index=$(active_index "$path"); then
    printf '%s\n' "${active_sizes[index]}"
    return 0
  fi
  if is_block_device "$path"; then
    bytes=$(blockdev --getsize64 "$path" 2>/dev/null) || return 1
  else
    bytes=$(stat -Lc %s -- "$path" 2>/dev/null) || return 1
  fi
  [[ "$bytes" =~ ^[1-9][0-9]{0,17}$ ]] || return 1
  printf '%s\n' "$bytes"
}

# Uma página a menos é normal quando o kernel informa a capacidade utilizável.
swap_size_matches() {
  local capacity=$1 requested=$2 tolerance=$3
  (( requested - capacity >= 0 && requested - capacity <= tolerance ))
}

check_planned_capacity() {
  local actual=$1 planned=$2 tolerance=$3
  [[ -n "$planned" ]] || return 0
  swap_size_matches "$actual" "$planned" "$tolerance" ||
    error_exit "O swap ativo tem capacidade diferente da planejada ($actual bytes ativos; $planned bytes planejados). A operação foi interrompida."
}

size_relation() {
  if swap_size_matches "$1" "$2" "$3"; then
    printf '%s\n' 'igual à referência'
  elif (( $1 < $2 )); then
    printf '%s\n' 'abaixo da referência'
  else
    printf '%s\n' 'acima da referência'
  fi
}

swap_identity() {
  local path=$1 metadata bytes
  metadata=$(stat -Lc '%d:%i:%r:%s:%y:%z' -- "$path") || return 1
  bytes=$(swap_capacity "$path") || return 1
  printf '%s %s\n' "$metadata" "$bytes"
}

swap_plan_snapshot() {
  local index path identity
  printf 'alvo existente: %s\n' "$target_exists"
  if [[ "$target_exists" == true ]]; then
    swap_identity "$target" || return 1
    if [[ "$fs_type" == zfs ]]; then
      zfs get -Hp -o value guid "$dataset" || return 1
    fi
  fi
  for index in "${!foreign_fstab[@]}"; do
    path=$(resolve_source "${foreign_fstab[index]}") || return 1
    same_device "$path" "${foreign_fstab_devices[index]}" || return 1
    identity=$(swap_identity "$path") || return 1
    printf '%q %s\n' "$path" "$identity"
  done
}

display_size() {
  if [[ -z "$1" ]]; then
    printf '%s\n' 'tamanho indisponível'
  else
    LC_ALL=C numfmt --to=iec-i --suffix=B --format='%.2f' "$1" 2>/dev/null || printf '%s bytes\n' "$1"
  fi
}

interactive_terminal() {
  [[ -t 0 && -t 1 ]]
}

show_swap_replacement() {
  local recommended_bytes=$1 planned_bytes=$2 index path state bytes comparison tolerance
  log_msg blue "Swaps existentes no fstab:"
  for index in "${!foreign_fstab[@]}"; do
    path=${foreign_fstab_devices[index]}
    state='inativo; tamanho alocado'
    tolerance=0
    if active_index "$path" >/dev/null; then
      state='ativo; capacidade útil'
      tolerance=$page_size
    fi
    bytes=$(swap_capacity "$path") || bytes=
    comparison=
    if [[ -n "$bytes" && -n "$recommended_bytes" && "${#foreign_fstab[@]}" == 1 ]]; then
      comparison="; $(size_relation "$bytes" "$recommended_bytes" "$tolerance")"
    fi
    log_msg blue "  ${foreign_fstab[index]}: $(display_size "$bytes") ($state$comparison)"
  done
  log_msg blue "Tamanho de referência pela RAM: $(display_size "$recommended_bytes")."
  log_msg blue "Alvo da troca: $target ($(display_size "$planned_bytes"))."
  log_msg yellow "As entradas antigas serão substituídas no fstab; os arquivos e volumes fora do alvo não serão apagados."
}

confirm_change() {
  local answer
  printf '%s [s/N] ' "$1"
  IFS= read -r answer || return 1
  [[ "${answer,,}" == s || "${answer,,}" == sim ]]
}

select_target() {
  local root_source
  fs_type=$(findmnt --mountpoint / --noheadings --output FSTYPE) ||
    error_exit "Não foi possível identificar o sistema de arquivos raiz."
  target=$SWAP_FILE
  if [[ "$fs_type" == zfs ]]; then
    check_command zfs
    root_source=$(findmnt --mountpoint / --noheadings --output SOURCE) ||
      error_exit "Não foi possível identificar o dataset raiz."
    pool=${root_source%%/*}
    [[ "$pool" =~ ^[[:alpha:]][[:alnum:]_.:-]*$ ]] || error_exit "Nome de pool ZFS inválido."
    dataset=$pool/swap
    target=$ZVOL_DIR/$dataset
  fi
}

inspect_target() {
  local datasets name kind
  target_exists=false
  if [[ "$fs_type" == zfs ]]; then
    datasets=$(zfs list -H -d 1 -o name,type "$pool") ||
      error_exit "Falha ao listar datasets do pool $pool."
    while IFS=$'\t' read -r name kind; do
      [[ "$name" == "$dataset" ]] || continue
      [[ "$kind" == volume ]] || error_exit "$dataset já existe e não é um zvol; nada será removido."
      target_exists=true
    done <<< "$datasets"
    if [[ "$target_exists" == true ]]; then
      is_block_device "$target" || error_exit "O dispositivo do zvol não está disponível: $target."
    elif [[ -e "$target" || -L "$target" ]]; then
      error_exit "O caminho $target já existe, mas não corresponde a um zvol esperado."
    fi
  elif [[ -e "$target" || -L "$target" ]]; then
    [[ ! -L "$target" && -f "$target" && $(stat -c '%a:%h' -- "$target") == '600:1' && -O "$target" ]] ||
      error_exit "$target deve ser um arquivo regular do root, modo 0600 e sem links."
    target_exists=true
  fi
  if [[ "$target_exists" == true ]]; then
    swap_signature "$target" || error_exit "$target não tem assinatura swap válida; nada será sobrescrito."
  fi
}

migration_guards() {
  local file settings name _source _key opts units line state unit active_source types source_fs target_fs
  local -a resume_files=("$INITRAMFS_DIR/initramfs.conf" "$INITRAMFS_DIR/conf.d/"*)
  settings=$(cat -- "$CMDLINE") || error_exit "Não foi possível ler os parâmetros do kernel."
  if [[ "$settings" =~ (^|[[:space:]])resume(_offset)?= ]]; then
    error_exit "Hibernação configurada no boot. Faça a migração de swap manualmente."
  fi
  for file in "${resume_files[@]}"; do
    [[ -f "$file" ]] || continue
    settings=$(sed -nE '/^[[:space:]]*(export[[:space:]]+)?RESUME[[:space:]]*=/p' "$file") ||
      error_exit "Não foi possível ler $file."
    while IFS= read -r line; do
      [[ -z "$line" || "$line" =~ ^[[:space:]]*(export[[:space:]]+)?RESUME[[:space:]]*=[[:space:]]*[\"\']?(none|auto)?[\"\']?([[:space:]]*\#.*|[[:space:]]*)$ ]] ||
        error_exit "Hibernação configurada em $file. Faça a migração manualmente."
    done <<< "$settings"
  done
  if [[ -f "$CRYPTTAB" ]]; then
    while read -r name _source _key opts _ || [[ -n "$name" ]]; do
      [[ -z "$name" || "$name" == \#* ]] && continue
      [[ ",$opts," != *,swap,* ]] || error_exit "Swap gerenciado por crypttab. Faça a migração manualmente."
    done < "$CRYPTTAB"
  fi
  # A migração por fstab não pode suprimir unidades administradas separadamente.
  if [[ -d "$SYSTEMD_DIR" ]]; then
    units=$(systemctl list-unit-files --type=swap --no-legend --no-pager) ||
      error_exit "Não foi possível inventariar as unidades de swap do systemd."
    while read -r unit state _; do
      [[ -n "$unit" ]] || continue
      [[ "$state" == generated ]] ||
        error_exit "Unidade de swap independente ($unit). Faça a migração manualmente."
      active_source=$(systemctl show --property=SourcePath --value -- "$unit") ||
        error_exit "Não foi possível verificar a origem de $unit."
      [[ "$active_source" == "$FSTAB" ]] ||
        error_exit "Unidade de swap não gerada pelo fstab ($unit). Faça a migração manualmente."
    done <<< "$units"
  fi
  for active_source in "${foreign_fstab_devices[@]}"; do
    if [[ -z "$active_source" || "$active_source" == *[[:space:]\\]* ]] ||
       { [[ ! -f "$active_source" ]] && ! is_block_device "$active_source"; } ||
       ! swap_signature "$active_source"; then
      error_exit "O fstab contém um swap inacessível ou não reconhecido. Revise a entrada antes de migrar."
    fi
    if is_block_device "$active_source"; then
      types=$(lsblk --inverse --raw --noheadings --output TYPE -- "$active_source") ||
        error_exit "Não foi possível verificar a cadeia de dispositivos de $active_source."
      [[ -n "$types" ]] || error_exit "Cadeia de dispositivos vazia para $active_source."
      if grep -qx '[[:space:]]*crypt[[:space:]]*' <<< "$types"; then
        error_exit "Swap em dispositivo criptografado ($active_source). Faça a migração manualmente."
      fi
    else
      source_fs=$(stat -Lc %d -- "$active_source") || error_exit "Não foi possível verificar $active_source."
      target_fs=$(stat -c %d -- "${target%/*}/") || error_exit "Não foi possível verificar o filesystem de $target."
      [[ "$source_fs" == "$target_fs" ]] ||
        error_exit "Swap em outro sistema de arquivos ($active_source). Faça a migração manualmente."
    fi
  done
}

check_space() {
  local bytes required
  if [[ "$fs_type" == zfs ]]; then
    bytes=$(zfs get -Hp -o value available "$pool") || error_exit "Falha ao consultar espaço no pool ZFS."
  else
    bytes=$(df -B1 --output=avail -- "${target%/*}/" | awk 'NR == 2 {print $1}') ||
      error_exit "Falha ao consultar espaço no sistema de arquivos."
  fi
  [[ "$bytes" =~ ^[0-9]{1,18}$ ]] || error_exit "Valor de espaço disponível inválido."
  required=$((size_bytes + size_bytes / 5 + 1024 ** 3))
  (( bytes >= required )) ||
    error_exit "Espaço insuficiente: disponíveis $bytes bytes, necessários $required bytes (com margem)."
}

prepare_swapfile() {
  local use_dd=${1:-false}
  if [[ -z "$work_dir" ]]; then
    work_dir=$(mktemp -d -- "${target}.work.XXXXXX") || error_exit "Falha ao criar diretório temporário."
  fi
  staged_file=$work_dir/next
  prepared_with_dd=false
  if [[ "$fs_type" == btrfs ]]; then
    btrfs filesystem mkswapfile --size "$size_bytes" "$staged_file" ||
      error_exit "Falha ao preparar o arquivo NOCOW no Btrfs."
    chmod 600 -- "$staged_file"
    btrfs inspect-internal map-swapfile "$staged_file" >/dev/null ||
      error_exit "O Btrfs não pôde mapear o arquivo de swap."
    return
  fi

  : > "$staged_file"
  chmod 600 -- "$staged_file"
  if [[ "$use_dd" == true ]] || ! fallocate -l "$size_bytes" -- "$staged_file" 2>/dev/null; then
    prepared_with_dd=true
    dd if=/dev/zero of="$staged_file" bs=1M count="$((size_bytes / 1024 ** 2))" status=none ||
      error_exit "Falha ao alocar o arquivo de swap com dd."
  fi
  mkswap -- "$staged_file" >/dev/null || error_exit "Falha ao inicializar o arquivo de swap."
}

create_zvol() {
  local page_size=$1
  zfs create -V "$size_bytes" -b "$page_size" \
    -o compression=zle -o logbias=throughput -o sync=always \
    -o primarycache=metadata -o secondarycache=none -o com.sun:auto-snapshot=false \
    "$dataset" || error_exit "Falha ao criar o zvol $dataset."
  zvol_created=true
  zvol_guid=$(zfs get -Hp -o value guid "$dataset") ||
    error_exit "Não foi possível confirmar a identidade do zvol recém-criado: $dataset."
  [[ "$zvol_guid" =~ ^[0-9]+$ ]] || error_exit "Identificador inválido para o zvol $dataset."

  if command -v udevadm >/dev/null; then
    udevadm settle --timeout=10 || :
  fi
  for _ in {1..20}; do
    is_block_device "$target" && break
    sleep 0.2
  done
  is_block_device "$target" || error_exit "Dispositivo não encontrado: $target."
  mkswap -- "$target" >/dev/null || error_exit "Falha ao inicializar o zvol $dataset."
}

install_staged_file() {
  installed_id=$(stat -c '%d:%i' -- "$staged_file") || error_exit "Falha ao identificar o arquivo de swap preparado."
  if ! mv -T --no-clobber -- "$staged_file" "$target" || [[ -e "$staged_file" ]]; then
    error_exit "Não foi possível instalar o novo arquivo de swap: $target."
  fi
  file_installed=true
}

activation_args() {
  local options=$1 priority=$2 opt
  local -a tokens
  swap_args=()
  IFS=, read -ra tokens <<< "$options"
  for opt in "${tokens[@]}"; do
    case "$opt" in
      discard) swap_args+=(--discard) ;;
      discard=once|discard=pages) swap_args+=("--$opt") ;;
      pri=*) [[ -n "$priority" ]] || swap_args+=(--priority "${opt#pri=}") ;;
    esac
  done
  if [[ -n "$priority" && "$priority" != -* ]]; then
    swap_args+=(--priority "$priority")
  fi
}

find_fstab_options() {
  local device=$1 index
  for index in "${!foreign_fstab_devices[@]}"; do
    if same_device "$device" "${foreign_fstab_devices[index]}"; then
      printf '%s\n' "${foreign_fstab_options[index]}"
      return
    fi
  done
  return 1
}

can_count_other_swap() {
  local device=$1 chain
  is_block_device "$device" || return 0
  chain=$(LC_ALL=C lsblk --inverse --raw --noheadings --output KNAME -- "$device" 2>/dev/null) || return 1
  # A capacidade lógica do zram depende da mesma RAM que MemAvailable estima.
  [[ -n "$chain" ]] && ! grep -qxE 'zram[0-9]+' <<< "$chain"
}

check_swapoff_memory() {
  local target_device=$1 table line device size used extra available_kib
  local target_used_kib=-1 other_free_kib=0

  if ! table=$(LC_ALL=C swapon --show=NAME,SIZE,USED --bytes --raw --noheadings); then
    log_msg red "Desativação de $target_device cancelada: não foi possível consultar o uso dos swaps ativos." >&2
    return 1
  fi
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    read -r device size used extra <<< "$line"
    if [[ "$device" != /* || "$device" == *\\* || ! "$size" =~ ^[1-9][0-9]{0,17}$ ||
          ! "$used" =~ ^(0|[1-9][0-9]{0,17})$ || -n "$extra" ]] || (( used > size )); then
      log_msg red "Desativação de $target_device cancelada: dados de uso de swap inválidos." >&2
      return 1
    fi
    # Compara em KiB, a mesma unidade de MemAvailable; o espaço do alvo não conta.
    if same_device "$device" "$target_device"; then
      target_used_kib=$(((used + 1023) / 1024))
    elif (( used < size )) && can_count_other_swap "$device"; then
      other_free_kib=$((other_free_kib + (size - used) / 1024))
    fi
  done <<< "$table"

  if (( target_used_kib < 0 )); then
    log_msg red "Desativação de $target_device cancelada: o alvo não consta no inventário de swaps ativos." >&2
    return 1
  fi
  if (( target_used_kib == 0 )); then return 0; fi

  if ! available_kib=$(awk '$1 == "MemAvailable:" && $3 == "kB" {print $2; exit}' "$MEMINFO") ||
     [[ ! "$available_kib" =~ ^(0|[1-9][0-9]{0,15})$ ]]; then
    log_msg red "Desativação de $target_device cancelada: não foi possível obter MemAvailable." >&2
    return 1
  fi
  if (( target_used_kib > available_kib + other_free_kib )); then
    log_msg red "Desativação de $target_device cancelada: capacidade estimada insuficiente para liberar $target_used_kib KiB em uso. RAM disponível: $available_kib KiB; livre contabilizado nos outros swaps: $other_free_kib KiB." >&2
    log_msg yellow "Reduza a carga de memória ou disponibilize outro swap e tente novamente." >&2
    return 1
  fi
  return 0
}

deactivate_old() {
  local device=$1 priority=$2 options=$3
  check_swapoff_memory "$device" || exit 1
  off_devices+=("$device") off_priorities+=("$priority") off_options+=("$options")
  swapoff -- "$device" || error_exit "Falha ao desativar $device."
}

render_fstab() {
  local line _source _mount type _rest index target_index found=false keep
  for index in "${!fstab_lines[@]}"; do
    line=${fstab_lines[index]}
    if [[ ! "$line" =~ ^[[:space:]]*($|\#) ]]; then
      read -r _source _mount type _rest <<< "$line"
      if [[ "$type" == swap ]]; then
        keep=false
        for target_index in "${target_entries[@]}"; do
          if [[ "$index" == "$target_index" ]]; then
            keep=true
            break
          fi
        done
        if [[ "$keep" == true && "$found" == false ]]; then
          printf '%s\n' "$line"
          found=true
          continue
        fi
        [[ "$replace" == true || "$keep" == true ]] && continue
      fi
    fi
    printf '%s\n' "$line"
  done
  if [[ "$found" == false ]]; then
    printf '%s none swap sw 0 0\n' "$target"
  fi
}

prepare_fstab() {
  fstab_tmp=$(mktemp -- "${FSTAB}.swap.XXXXXX") || error_exit "Falha ao preparar o fstab."
  cp --attributes-only --preserve=all -- "$FSTAB" "$fstab_tmp" ||
    error_exit "Falha ao preservar os metadados do fstab."
  render_fstab > "$fstab_tmp"
  if cmp -s -- "$fstab_tmp" "$FSTAB"; then
    rm -f -- "$fstab_tmp"
    fstab_tmp=
    return
  fi
  fstab_backup=$(mktemp -- "${FSTAB}.backup.$(date +%Y%m%d_%H%M%S).XXXXXX") ||
    error_exit "Falha ao reservar o backup do fstab."
  cp --preserve=all -- "$FSTAB" "$fstab_backup" ||
    error_exit "Falha ao gravar o backup do fstab."
}

rollback() {
  local rc=$? index device actual_guid healthy=true safe_to_remove=true
  trap - EXIT
  trap '' INT TERM HUP
  set +e
  if [[ "$committed" != true && ( "$activation_started" == true || "${#off_devices[@]}" -gt 0 ) ]]; then
    if read_active_swaps; then
      for index in "${!off_devices[@]}"; do
        device=${off_devices[index]}
        [[ -n "$work_dir" && -e "$work_dir/previous" ]] && same_device "$device" "$target" && continue
        active_index "$device" >/dev/null && continue
        activation_args "${off_options[index]}" "${off_priorities[index]}"
        swapon "${swap_args[@]}" -- "$device" || { log_msg red "Não foi possível reativar $device." >&2; healthy=false; }
      done
      if [[ "$activation_started" == true ]]; then
        if [[ "$healthy" != true ]]; then
          safe_to_remove=false
        elif active_index "$target" >/dev/null; then
          if ! check_swapoff_memory "$target" || ! swapoff -- "$target"; then
            safe_to_remove=false
          fi
        fi
      fi
    else
      safe_to_remove=false
    fi
  fi

  if [[ "$committed" != true && "$safe_to_remove" == true ]]; then
    if [[ "$file_installed" == true ]]; then
      if [[ "$(stat -c '%d:%i' -- "$target")" != "$installed_id" ]] || ! rm -f -- "$target"; then
        safe_to_remove=false
      fi
    fi
    if [[ "$safe_to_remove" == true && -n "$work_dir" && -e "$work_dir/previous" ]]; then
      if mv -T --no-clobber -- "$work_dir/previous" "$target" && [[ ! -e "$work_dir/previous" ]]; then
        if [[ -n "$original_active" ]]; then
          activation_args "$target_options" "$original_priority"
          swapon "${swap_args[@]}" -- "$target" || log_msg red "Arquivo antigo restaurado, mas não reativado: $target." >&2
        fi
      else
        safe_to_remove=false
      fi
    fi
    if [[ "$zvol_created" == true ]]; then
      if [[ ! "$zvol_guid" =~ ^[0-9]+$ ]] ||
         ! actual_guid=$(zfs get -Hp -o value guid "$dataset") ||
         [[ "$actual_guid" != "$zvol_guid" ]]; then
        log_msg red "Identidade do zvol não confirmada; não removido: $dataset." >&2
      elif ! zfs destroy "$dataset"; then
        log_msg red "Não foi possível remover o zvol criado nesta execução: $dataset." >&2
      fi
    fi
  fi
  if [[ "$safe_to_remove" == true ]]; then
    if [[ -n "$work_dir" ]]; then
      rm -f -- "$work_dir/next" "$work_dir/previous"
      rmdir -- "$work_dir" 2>/dev/null || :
    fi
  else
    log_msg red "Rollback incompleto. Verifique os swaps ativos; recursos preservados: $target ${work_dir:-}." >&2
  fi
  if [[ -n "$fstab_tmp" ]]; then
    rm -f -- "$fstab_tmp"
  fi
  exit "$rc"
}

configure_tuning() {
  local preview=$1 contents tmp create=false
  contents=$'# Gerenciado pelo swap.sh\nvm.swappiness = 10\nvm.vfs_cache_pressure = 50\nvm.dirty_ratio = 15\nvm.dirty_background_ratio = 5'
  if [[ -L "$SYSCTL_FILE" || ( -e "$SYSCTL_FILE" && ! -f "$SYSCTL_FILE" ) ]]; then
    log_msg yellow "Ajustes não aplicados: $SYSCTL_FILE não é um arquivo regular."
    return
  fi
  if [[ -e "$SYSCTL_FILE" ]]; then
    if ! cmp -s -- "$SYSCTL_FILE" <(printf '%s\n' "$contents"); then
      log_msg yellow "Ajustes não aplicados: $SYSCTL_FILE já existe com conteúdo diferente."
      return
    fi
  else
    create=true
  fi
  if [[ "$preview" == true ]]; then
    if [[ "$create" == true ]]; then
      log_msg blue "Criar $SYSCTL_FILE e tentar aplicar os ajustes após configurar o swap:"
    else
      log_msg blue "Reutilizar $SYSCTL_FILE e tentar reaplicar os ajustes após configurar o swap:"
    fi
    printf '%s\n' "$contents"
    return
  fi
  if [[ "$create" == true ]]; then
    if ! { mkdir -p -- "${SYSCTL_FILE%/*}" &&
           tmp=$(mktemp -- "${SYSCTL_FILE}.XXXXXX") &&
           printf '%s\n' "$contents" > "$tmp" &&
           chmod 644 -- "$tmp" &&
           ln -T -- "$tmp" "$SYSCTL_FILE"; }; then
      if [[ -n "${tmp:-}" ]]; then rm -f -- "$tmp"; fi
      log_msg yellow "Não foi possível gravar os ajustes em $SYSCTL_FILE."
      return
    fi
    rm -f -- "$tmp"
  fi
  if sysctl -p "$SYSCTL_FILE" >/dev/null; then
    log_msg green "Ajustes de memória aplicados e registrados em $SYSCTL_FILE."
  else
    log_msg yellow "Swap configurado, mas nem todos os ajustes de memória puderam ser aplicados."
  fi
}

show_fstab_swaps() {
  printf '%s\n' "$1" | awk '$1 !~ /^#/ && $3 == "swap" {print "  " $0; found=1} END {if (!found) print "  (nenhuma)"}'
}

show_dry_run_inventory() {
  local index backend=swapfile
  if [[ "$fs_type" == zfs ]]; then backend=zvol; fi
  log_msg blue "Backend: $backend ($fs_type). Alvo: $target."
  log_msg blue 'Swaps ativos no momento (capacidade útil):'
  for index in "${!active_devices[@]}"; do
    log_msg blue "  ${active_devices[index]}: $(display_size "${active_sizes[index]}") (prioridade ${active_priorities[index]})"
  done
  if (( ${#active_devices[@]} == 0 )); then log_msg blue '  (nenhum)'; fi
  log_msg blue "Entradas de swap atuais em $FSTAB:"
  show_fstab_swaps "${original_fstab%.}"
}

show_dry_run_plan() {
  local current='' device proposed_fstab
  if [[ "$target_exists" == true ]]; then
    current=$(swap_capacity "$target") || current=
    log_msg blue "Tamanho atual do alvo: $(display_size "$current")."
  fi
  log_msg blue "Tamanho planejado: $(display_size "${planned_bytes:-$current}")."
  if [[ -n "$authorization_error" ]]; then
    log_msg yellow 'Plano bloqueado sem --allow-zvol-swap; as operações abaixo são apenas informativas.'
  fi
  if [[ -n "$confirmation" ]]; then
    log_msg yellow "Confirmação necessária na execução real: $question"
    if [[ "$confirmation" == migrate && "$fs_type" == zfs && "$allow_zvol_swap" == false ]]; then
      log_msg yellow 'A confirmação da migração também inclui a aceitação do risco de usar swap em zvol.'
    fi
  fi
  if [[ "$provision" == true ]]; then
    log_msg blue 'Espaço para alocação verificado no momento da consulta.'
    if [[ "$fs_type" == zfs ]]; then
      log_msg blue "Criar e inicializar o zvol $dataset."
    elif [[ "$target_exists" == true ]]; then
      log_msg blue "Redimensionar $target preparando um novo arquivo e preservando o anterior até concluir a troca."
      if [[ -n "$original_active" ]]; then
        log_msg blue "Desativar $original_active antes de ativar o novo arquivo."
      fi
    else
      log_msg blue "Criar e inicializar o arquivo $target."
    fi
    if [[ "$fs_type" == btrfs ]]; then log_msg blue 'Preparar o arquivo com NOCOW e verificar seu mapeamento.'; fi
  fi
  if [[ "$activate_target" == true ]]; then
    log_msg blue "Ativar $target e confirmar a ativação."
  else
    log_msg blue "Manter $original_active ativo, sem redimensionar."
  fi
  if [[ -n "$planned_bytes" ]]; then log_msg blue 'Conferir a capacidade útil informada pelo kernel com o tamanho planejado.'; fi
  if [[ "$migrate" == true ]]; then
    log_msg blue 'Migrar a configuração para o alvo sem remover arquivos ou volumes externos.'
    for device in "${old_devices[@]}"; do
      log_msg blue "  Desativar $device após verificar o alvo."
    done
  fi
  proposed_fstab=$(render_fstab && printf .)
  if [[ "$proposed_fstab" != "$original_fstab" ]]; then
    log_msg blue "Fazer backup e atualizar $FSTAB. Entradas de swap resultantes:"
    show_fstab_swaps "${proposed_fstab%.}"
    if [[ -d "$SYSTEMD_DIR" ]]; then log_msg blue 'Recarregar as unidades do systemd.'; fi
  else
    log_msg blue "Manter $FSTAB sem alterações."
  fi
  if [[ "$tune" == true ]]; then
    configure_tuning true
  else
    log_msg blue 'Manter os ajustes de memória virtual (--tune não solicitado).'
  fi
  log_msg blue "A execução real tenta registrar a operação em $LOG_FILE."
  log_msg yellow 'Só na execução real: adquirir o bloqueio, confirmar o resultado da alocação, da ativação e das gravações aplicáveis.'
  if (( ${#old_devices[@]} )) || [[ "$provision" == true && -n "$original_active" ]]; then
    log_msg yellow 'O uso de swap e a RAM disponível serão reavaliados imediatamente antes de cada swapoff, inclusive na recuperação.'
  fi
}

main() {
  local custom_size='' replace=false allow_zvol_swap=false size='' size_bytes allocated page_size index device options
  local interactive=false migrate=false confirmation='' question recommendation recommended_bytes
  local planned_bytes='' planned_tolerance=0 active_snapshot storage_snapshot current_snapshot
  local assess_target=false size_tolerance=0 target_status
  local fs_type target pool='' dataset='' target_exists original_fstab fstab_tmp='' fstab_backup=''
  local original_active='' original_priority='' work_dir='' staged_file='' fstab_changed=false
  local zvol_created=false zvol_guid='' file_installed=false installed_id=''
  local prepared_with_dd=false activate_target=false activation_started=false committed=false
  local log_enabled=false tune=false dry_run=false authorization_error=''
  local -a active_devices active_sizes active_priorities foreign_fstab foreign_fstab_devices
  local -a foreign_fstab_options target_entries fstab_lines swap_args
  local -a old_devices=() old_priorities=() old_options=() off_devices=() off_priorities=() off_options=()

  while (( $# )); do
    case "$1" in
      --size)
        [[ $# -ge 2 ]] || error_exit "Informe um tamanho após --size."
        custom_size=$2
        size_bytes=$(parse_size_to_bytes "$custom_size") || error_exit "Tamanho inválido: use um inteiro positivo seguido de M ou G."
        shift ;;
      --replace-existing) replace=true ;;
      --allow-zvol-swap) allow_zvol_swap=true ;;
      --tune) tune=true ;;
      --dry-run) dry_run=true ;;
      --help) exibir_ajuda; return ;;
      *) error_exit "Opção inválida: $1. Consulte --help." ;;
    esac
    shift
  done
  require_root
  for device in findmnt findfs swapon swapoff blkid lsblk mkswap stat mktemp cmp df awk flock; do
    check_command "$device"
  done
  if [[ "$tune" == true ]]; then check_command sysctl; fi
  if [[ "$dry_run" == true ]]; then
    log_msg blue 'Simulação (--dry-run): não altera a configuração do sistema.'
  else
    umask 077
    [[ ! -L "$LOCK_FILE" && ( ! -e "$LOCK_FILE" || ( -f "$LOCK_FILE" && -O "$LOCK_FILE" ) ) ]] ||
      error_exit "Arquivo de bloqueio inválido: $LOCK_FILE."
    exec 9>>"$LOCK_FILE"
    flock -n 9 || error_exit "Outra execução de swap.sh está em andamento."
  fi
  if [[ -t 1 && -z "${NO_COLOR-}" ]]; then
    exibir_banner
  else
    log_msg green "Script de configuração de SWAP versão $SCRIPT_VERSION"
  fi
  if interactive_terminal; then interactive=true; fi

  select_target
  [[ -f "$FSTAB" && ! -L "$FSTAB" ]] || error_exit "O fstab deve ser um arquivo regular, sem link simbólico."
  original_fstab=$(read_fstab) || error_exit "Não foi possível ler o fstab."
  read_active_swaps || error_exit "Não foi possível inventariar os swaps ativos; nenhuma alteração realizada."
  if [[ "$dry_run" == true ]]; then show_dry_run_inventory; fi
  analyze_fstab
  for index in "${!active_devices[@]}"; do
    device=${active_devices[index]}
    if same_device "$device" "$target"; then
      original_active=$device
      original_priority=${active_priorities[index]}
    else
      old_devices+=("$device")
      old_priorities+=("${active_priorities[index]}")
    fi
  done

  if (( ${#old_devices[@]} + ${#foreign_fstab[@]} > 0 )); then
    migrate=true
    if [[ "$replace" == false ]]; then
      if [[ "$interactive" == false ]]; then
        log_msg yellow "Swap existente preservado. Para migrar um swap do fstab sem terminal, use --replace-existing após revisar a configuração."
        if [[ "$dry_run" == true ]]; then log_msg blue 'Nenhuma alteração planejada sem autorização de migração.'; fi
        return 0
      fi
      confirmation=migrate
    fi
    migration_guards
    for device in "${old_devices[@]}"; do
      options=$(find_fstab_options "$device") ||
        error_exit "Swap ativo fora do fstab ($device). Faça a migração manualmente."
      old_options+=("$options")
    done
  fi

  if [[ "$fs_type" != zfs ]]; then
    case "$fs_type" in
      ext2|ext3|ext4|xfs) ;;
      btrfs) check_command btrfs ;;
      *) error_exit "Sistema de arquivos sem suporte para swapfile: $fs_type." ;;
    esac
  fi
  inspect_target
  if [[ "$target_exists" == false && -n "$original_active" ]]; then
    error_exit "O swap ativo $original_active não pôde ser identificado no disco."
  fi
  if [[ -z "$original_active" && ",$target_options," == *,noauto,* ]]; then
    error_exit "O alvo $target está inativo e tem noauto no fstab. A configuração foi preservada."
  fi

  if [[ -z "$custom_size" ]]; then
    size=$(recommended_size) || error_exit "Não foi possível detectar a RAM."
    size_bytes=$(parse_size_to_bytes "$size")
  fi

  local provision=true
  if [[ -n "$custom_size" || ( "$interactive" == true && "$replace" == false && "$confirmation" != migrate ) ]]; then
    assess_target=true
  fi
  if [[ "$target_exists" == false || "$migrate" == true || "$assess_target" == true ]]; then
    page_size=$(getconf PAGESIZE) || error_exit "Não foi possível obter o tamanho de página do kernel."
    [[ "$page_size" =~ ^[1-9][0-9]{0,6}$ ]] || error_exit "Tamanho de página do kernel inválido."
  fi
  if [[ "$target_exists" == true ]]; then
    provision=false
    if [[ "$assess_target" == true ]]; then
      allocated=$(swap_capacity "$target") || error_exit "Não foi possível consultar o tamanho do swap existente."
      target_status='inativo; tamanho alocado'
      if [[ -n "$original_active" ]]; then
        target_status='ativo; capacidade útil'
        size_tolerance=$page_size
      fi
      if [[ "$interactive" == true && "$confirmation" != migrate ]]; then
        log_msg blue "Swap atual em $target: $(display_size "$allocated") ($target_status)."
        if [[ -z "$custom_size" ]]; then
          log_msg blue "Tamanho de referência pela RAM: $(display_size "$size_bytes")."
        else
          log_msg blue "Tamanho solicitado: $(display_size "$size_bytes")."
        fi
      fi
      if swap_size_matches "$allocated" "$size_bytes" "$size_tolerance"; then
        if [[ "$interactive" == true && "$confirmation" != migrate ]]; then
          log_msg green "Tamanho adequado. O swap existente será mantido sem redimensionar."
        fi
      elif [[ "$fs_type" == zfs ]]; then
        [[ -z "$custom_size" ]] || error_exit "O zvol existente não será redimensionado automaticamente: $dataset."
        log_msg yellow "O zvol existente será mantido. O script não redimensiona zvols."
      else
        migration_guards
        provision=true
        if [[ "$interactive" == true && "$replace" == false && -z "$confirmation" ]]; then
          confirmation=resize
        fi
      fi
    fi
  fi
  # A capacidade planejada independe do modo de confirmação.
  if [[ "$provision" == true ]]; then
    check_space
    planned_bytes=$size_bytes
    planned_tolerance=$page_size
  elif [[ "$migrate" == true ]]; then
    planned_bytes=$(swap_capacity "$target") || error_exit "Não foi possível verificar o tamanho do alvo."
    if [[ -z "$original_active" ]]; then planned_tolerance=$page_size; fi
  elif [[ -z "$original_active" && -n "$custom_size" ]]; then
    planned_bytes=$size_bytes
    planned_tolerance=$page_size
  fi

  if [[ -z "$original_active" || "$provision" == true ]]; then activate_target=true; fi
  if [[ "$fs_type" == zfs && ( "$activate_target" == true || "$migrate" == true ) ]]; then
    log_msg yellow "AVISO: swap em zvol pode travar o Linux sob pressão de memória, mesmo com as opções recomendadas."
    log_msg yellow "O ZFS pode precisar de memória para gravar no zvol enquanto o kernel tenta liberar memória usando o swap."
    log_msg yellow "Prefira uma partição de swap fora do ZFS."
    if [[ "$migrate" == true ]]; then
      log_msg yellow "Após a migração, o zvol será o único swap configurado."
    fi
    if [[ "$allow_zvol_swap" == false ]]; then
      if [[ "$interactive" == false ]]; then
        authorization_error='Sem terminal, criar, ativar ou migrar para swap em zvol exige --allow-zvol-swap. Nenhum swap foi alterado.'
        [[ "$dry_run" == true ]] || error_exit "$authorization_error"
      elif [[ -z "$confirmation" ]]; then
        confirmation=zvol
      fi
    fi
  fi

  if [[ -n "$confirmation" ]]; then
    # A ocupação varia durante a pergunta e só é verificada antes de swapoff.
    active_snapshot=$(declare -p active_devices active_sizes active_priorities)
    storage_snapshot=$(swap_plan_snapshot) || error_exit "Não foi possível verificar os arquivos ou volumes da troca."
    if [[ "$target_exists" == true && "$assess_target" == true ]]; then
      [[ "$(swap_capacity "$target")" == "$allocated" ]] ||
        error_exit "O tamanho do alvo mudou durante o planejamento. Execute novamente."
    fi
    if [[ "$migrate" == true ]]; then
      recommendation=$size
      if [[ -z "$recommendation" ]]; then recommendation=$(recommended_size) || recommendation=; fi
      recommended_bytes=
      if [[ -n "$recommendation" ]]; then recommended_bytes=$(parse_size_to_bytes "$recommendation"); fi
      show_swap_replacement "$recommended_bytes" "$planned_bytes"
      question='Deseja substituir o swap existente?'
    elif [[ "$confirmation" == resize ]]; then
      log_msg blue "Redimensionamento de $target: $(display_size "$allocated") para $(display_size "$planned_bytes")."
      if [[ -n "$original_active" ]]; then
        log_msg yellow "O arquivo atual precisa ser desativado antes de ativar o novo."
      fi
      question='Deseja redimensionar o swap existente?'
    else
      question='Deseja continuar com swap em zvol?'
    fi
    if [[ "$dry_run" == false ]]; then
      if ! confirm_change "$question"; then
        log_msg yellow "Troca cancelada. Swap existente preservado."
        return 0
      fi
      [[ "$(read_fstab)" == "$original_fstab" ]] ||
        error_exit "O fstab foi alterado durante a confirmação. Execute novamente."
      read_active_swaps || error_exit "Não foi possível verificar os swaps após a confirmação."
      [[ "$(declare -p active_devices active_sizes active_priorities)" == "$active_snapshot" ]] ||
        error_exit "Os swaps ativos mudaram durante a confirmação. Execute novamente."
      inspect_target
      current_snapshot=$(swap_plan_snapshot) || error_exit "Não foi possível revalidar os arquivos ou volumes da troca."
      [[ "$current_snapshot" == "$storage_snapshot" ]] ||
        error_exit "O arquivo ou volume de swap mudou durante a confirmação. Execute novamente."
      if [[ "$migrate" == true || "$confirmation" == resize ]]; then migration_guards; fi
      if [[ "$provision" == true ]]; then check_space; fi
    fi
    if [[ "$confirmation" == migrate ]]; then replace=true; fi
  fi

  if [[ "$dry_run" == true ]]; then
    show_dry_run_plan
    [[ -z "$authorization_error" ]] || error_exit "$authorization_error"
    return 0
  fi

  if [[ ! -L "$LOG_FILE" && ( ! -e "$LOG_FILE" || -f "$LOG_FILE" ) ]] &&
     touch -- "$LOG_FILE" 2>/dev/null; then
    log_enabled=true
  fi

  trap rollback EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  log_msg blue "Alvo: $target. Swaps externos ativos a desativar: ${#old_devices[@]}."
  [[ "$(read_fstab)" == "$original_fstab" ]] || error_exit "O fstab foi alterado durante a execução."
  prepare_fstab

  if [[ "$provision" == true && "$fs_type" == zfs ]]; then
    create_zvol "$page_size"
  elif [[ "$provision" == true ]]; then
    prepare_swapfile
    if [[ "$target_exists" == true ]]; then
      if [[ -n "$original_active" ]]; then
        deactivate_old "$original_active" "$original_priority" "$target_options"
      fi
      mv -T -- "$target" "$work_dir/previous" || error_exit "Falha ao preservar o arquivo de swap antigo."
    fi
    install_staged_file
  fi

  if [[ "$activate_target" == true ]]; then
    activation_started=true
    activation_args "$target_options" "$original_priority"
    local swapon_error
    if ! swapon_error=$(LC_ALL=C swapon "${swap_args[@]}" -- "$target" 2>&1); then
      if [[ "$file_installed" == true && "$fs_type" != btrfs && "$prepared_with_dd" == false &&
            "$swapon_error" == *holes* ]]; then
        if ! read_active_swaps || active_index "$target" >/dev/null ||
           [[ "$(stat -c '%d:%i' -- "$target")" != "$installed_id" ]]; then
          error_exit "Não foi possível confirmar que o arquivo pode ser substituído pelo fallback."
        fi
        rm -- "$target" || error_exit "Falha ao retirar o arquivo que não pôde ser ativado."
        file_installed=false
        prepare_swapfile true
        install_staged_file
        swapon "${swap_args[@]}" -- "$target" || error_exit "Falha ao ativar $target após preparar com dd."
      else
        error_exit "Falha ao ativar $target: $swapon_error"
      fi
    fi
  fi
  if ! read_active_swaps || ! index=$(active_index "$target"); then
    error_exit "Não foi possível confirmar que o swap alvo está ativo."
  fi
  check_planned_capacity "${active_sizes[index]}" "$planned_bytes" "$planned_tolerance"
  if [[ "$activation_started" == true ]]; then
    log_msg green "Ativação confirmada: $target."
  else
    log_msg green "Swap já ativo: $target."
  fi
  for index in "${!old_devices[@]}"; do
    deactivate_old "${old_devices[index]}" "${old_priorities[index]}" "${old_options[index]}"
  done
  if ! read_active_swaps || ! index=$(active_index "$target") || (( ${#active_devices[@]} != 1 )); then
    error_exit "O estado final dos swaps ativos não corresponde ao plano."
  fi
  check_planned_capacity "${active_sizes[index]}" "$planned_bytes" "$planned_tolerance"

  [[ "$(read_fstab)" == "$original_fstab" ]] || error_exit "O fstab foi alterado durante a execução."
  if [[ -n "$fstab_tmp" ]]; then
    # Evita separar a confirmação do commit do rename por um sinal tratável.
    trap '' INT TERM HUP
    mv -T -- "$fstab_tmp" "$FSTAB" || error_exit "Falha ao gravar o fstab."
    fstab_tmp=
    fstab_changed=true
  fi
  committed=true
  trap - EXIT INT TERM HUP
  if [[ -n "$work_dir" ]]; then
    if ! rm -f -- "$work_dir/previous" || ! rmdir -- "$work_dir"; then
      log_msg yellow "Troca concluída, mas o diretório de trabalho não foi removido: $work_dir."
    fi
  fi

  umask 022
  if [[ "$fstab_changed" == true ]]; then
    log_msg green "Entrada de swap atualizada em $FSTAB. Backup: $fstab_backup"
    if [[ -d "$SYSTEMD_DIR" ]] && ! systemctl daemon-reload; then
      log_msg yellow "Não foi possível recarregar o systemd. Execute systemctl daemon-reload após verificar o fstab."
    fi
  fi
  if [[ "$tune" == true ]]; then configure_tuning false; fi
  index=$(active_index "$target")
  log_msg green "Swap ativo em $target: $(display_size "${active_sizes[index]}"). Não é necessário reiniciar."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
