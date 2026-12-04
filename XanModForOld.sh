#!/usr/bin/env bash
# XanModForOld: безопасная установка ядра из noble на Ubuntu/Debian amd64.
# bash XanModForOld.sh [x64v1|x64v2|x64v3|x64v4] [main|lts]
# Без автоматической перезагрузки, удаления ядер или изменения sysctl.
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
BOLD='' RESET='' RED='' GREEN='' YELLOW='' BLUE='' CYAN=''
if [[ -t 1 && -n ${TERM:-} && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]] && command -v tput >/dev/null && [[ $(tput colors 2>/dev/null || echo 0) =~ ^[0-9]+$ ]] && [[ $(tput colors) -ge 8 ]]; then
    BOLD=$(tput bold); RESET=$(tput sgr0); RED=$(tput setaf 1); GREEN=$(tput setaf 2); YELLOW=$(tput setaf 3); BLUE=$(tput setaf 4); CYAN=$(tput setaf 6)
fi
info(){ printf '%s\n' "${BOLD}${CYAN}[INFO]${RESET} $*"; }
ok(){ printf '%s\n' "${BOLD}${GREEN}[OK]${RESET} $*"; }
warn(){ printf '%s\n' "${BOLD}${YELLOW}[WARN]${RESET} $*" >&2; }
die(){ printf '%s\n' "${BOLD}${RED}[ERROR]${RESET} $*" >&2; exit 1; }
ask(){ local answer; read -r -p "$1 [y/N]: " answer </dev/tty || return 1; [[ $answer =~ ^[Yy]$ ]]; }
# Каждый видимый CPU должен поддерживать весь набор инструкций.
detect_cpu_level(){
    awk '
    /^flags[[:space:]]*:/ {
      delete flags; sub(/^[^:]*:/, ""); n=split($0,a,/[[:space:]]+/); for(i=1;i<=n;i++) flags[a[i]]=1
      v=1
      if(flags["cx16"] && flags["lahf_lm"] && flags["popcnt"] && flags["pni"] && flags["ssse3"] && flags["sse4_1"] && flags["sse4_2"]) {
        v=2
        if(flags["avx"] && flags["avx2"] && flags["bmi1"] && flags["bmi2"] && flags["f16c"] && flags["fma"] && (flags["abm"] || flags["lzcnt"]) && flags["movbe"] && flags["xsave"]) {
          v=3
          if(flags["avx512f"] && flags["avx512bw"] && flags["avx512cd"] && flags["avx512dq"] && flags["avx512vl"]) v=4
        }
      }
      if(!count || v<min) min=v; count++
    }
    END {if(!count) exit 1; print min}' "${1:-/proc/cpuinfo}"
}
valid_pkg(){ [[ $1 =~ ^linux-xanmod-(lts-|edge-|rt-)?x64v[1-4]$ || $1 =~ ^linux-(image|headers)-[a-zA-Z0-9.+~-]*xanmod[a-zA-Z0-9.+~-]*$ ]]; }
installed(){ [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || :) == installed ]]; }
trusted_dir(){ local m; [[ -d $1 && ! -L $1 && $(stat -c %u "$1") == 0 ]] || return 1; m=$(stat -c %a "$1") || return 1; (( (8#$m & 0022)==0 )); }
safe_file(){ local m; [[ ! -L $1 ]] || return 1; [[ -e $1 ]] || return 0; [[ -f $1 && $(stat -c %u "$1") == 0 && $(stat -c %h "$1") == 1 ]] || return 1; m=$(stat -c %a "$1") || return 1; (( (8#$m & 0022)==0 )); }
atomic_file(){ local tmp; safe_file "$2" && trusted_dir "$(dirname "$2")" || return 1; tmp=$(mktemp "$2.tmp.XXXXXXXX") || return 1; if ! install -m "$3" -- "$1" "$tmp" || ! mv -fT -- "$tmp" "$2"; then rm -f -- "$tmp"; return 1; fi; }
KEY=/usr/share/keyrings/xanmod-archive-keyring.gpg
SOURCE=/etc/apt/sources.list.d/xanmod-release.list
PIN=/etc/apt/preferences.d/90-xanmodforold
PACKAGE_STATE=/var/lib/xanmodforold
PACKAGE_MANIFEST=$PACKAGE_STATE/packages.list
FINGERPRINT=D38D7D1DA1349567ADED882D86F7D09EE734E623
REPO=https://deb.xanmod.org
WORK='' BACKUP='' REPO_DIRTY=0 COMMITTED=0 APT_STARTED=0
FILES=() NAMES=()
cleanup(){
    local rc=$? i f
    trap - EXIT
    if ((rc!=0 && REPO_DIRTY && !COMMITTED)); then
        warn 'Восстанавливаю прежние файлы APT.'
        for i in "${!FILES[@]}"; do
            f=${FILES[i]}
            if [[ -f $BACKUP/${NAMES[i]} ]]; then
                atomic_file "$BACKUP/${NAMES[i]}" "$f" "$(stat -c %a "$BACKUP/${NAMES[i]}")" || warn "Не удалось восстановить $f"
            else rm -f -- "$f" || warn "Не удалось удалить $f"; fi
        done
        warn 'После восстановления источников выполните apt-get update.'
    fi
    if ((rc!=0 && APT_STARTED)); then warn 'APT уже запускался: установленные пакеты автоматически не удаляю. Не перезагружайтесь до проверки dpkg и загрузчика.'; fi
    [[ -z $WORK ]] || rm -rf -- "$WORK"
    if ((rc!=0)) && [[ -n $BACKUP ]]; then warn "Резервные копии и диагностика: $BACKUP"; fi
    exit "$rc"
}
# Не допускаем другие активные источники того же репозитория. .sources
# разбираем по stanza: Enabled: no не считается активным источником.
check_sources(){
    local f
    shopt -s nullglob
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [[ -f $f ]] || continue
        if [[ $f == "$SOURCE" ]]; then
            # Зарезервированный старый файл: не затираем чужие строки.
            awk ' /^[[:space:]]*(#|$)/ {next} !(/^[[:space:]]*deb[[:space:]]/ && /https?:\/\/deb\.xanmod\.org([\/[:space:]]|$)/) {exit 1}' "$f" || die "В $f имеются посторонние записи."
            continue
        fi
        if [[ $f == *.sources ]]; then
            if awk 'BEGIN{RS="";IGNORECASE=1} {x=tolower($0); if(x ~ /(^|\n)[ \t]*enabled:[ \t]*no[ \t]*(\n|$)/) next; if(x ~ /https?:\/\/deb\.xanmod\.org([\/[:space:]]|$)/) found=1} END{exit !found}' "$f"; then die "Другой источник XanMod: $f. Сначала согласуйте его вручную."; fi
        elif grep -E '^[[:space:]]*deb(-src)?[[:space:]].*https?://deb\.xanmod\.org([/[:space:]]|$)' "$f" >/dev/null; then die "Другой источник XanMod: $f. Сначала согласуйте его вручную."; fi
    done
}
check_secure_boot(){
    local var state
    [[ -d /sys/firmware/efi ]] || return 0
    shopt -s nullglob
    for var in /sys/firmware/efi/efivars/SecureBoot-*; do
        state=$(od -An -tu1 -j4 -N1 "$var" | tr -d '[:space:]') || continue
        case $state in 0) return 0;; 1) die 'Secure Boot включён. Неподписанное ядро может не загрузиться.';; esac
    done
    if command -v mokutil >/dev/null; then
        state=$(mokutil --sb-state 2>&1 || :)
        [[ $state != *'SecureBoot enabled'* ]] || die 'Secure Boot включён.'
        [[ $state != *'SecureBoot disabled'* ]] || return 0
    fi
    die 'UEFI: не удалось подтвердить, что Secure Boot отключён.'
}
# Выбираем только реальный кандидат noble/main из репозитория XanMod.
candidate(){
    local p=$1 policy ver
    policy=$(apt-cache policy "$p") || return 1
    ver=$(awk '/Candidate:/{print $2;exit}' <<< "$policy")
    [[ -n $ver && $ver != '(none)' ]] || return 1
    awk -v v="$ver" '
      $1=="***" {active=($2==v);next}
      NF==2 && $2 ~ /^-?[0-9]+$/ {active=($1==v);next}
      active && $0 ~ /https?:\/\/deb\.xanmod\.org\/?[[:space:]]+noble\/main[[:space:]]/ && $0 ~ /amd64 Packages|all Packages/ {found=1}
      END{exit !found}' <<< "$policy" || return 1
    printf '%s\n' "$ver"
}
# apt-get -s печатает Inst pkg [old] (new ...). Любое удаление или
# обновление постороннего пакета запрещено. Новые зависимости допускаются
# только из обычных источников (pin блокирует прочие пакеты XanMod).
validate_plan(){
    local file=$1 line p ver tail
    PLAN_ARGS=(); PLAN_IMAGES=(); PLAN_PACKAGES=()
    while IFS= read -r line; do
        case $line in
            'Remv '*|'Purg '*) warn "Удаление пакета: $line"; return 1;;
            'Inst '*)
                p=${line#Inst }; p=${p%% *}; tail=${line#Inst "$p" }; p=${p%:amd64}; p=${p%:all}
                [[ $p =~ ^[a-z0-9][a-z0-9.+-]*$ ]] || return 1
                if [[ $tail == \[* ]] && ! valid_pkg "$p"; then warn "Обновление стороннего пакета: $p"; return 1; fi
                [[ $tail == *'('* ]] || return 1; ver=${tail#*\(}; ver=${ver%% *}
                [[ $ver =~ ^[a-zA-Z0-9.+:~_-]+$ ]] || return 1
                if valid_pkg "$p"; then [[ $(candidate "$p") == "$ver" ]] || { warn "Не подтверждён источник $p=$ver"; return 1; }
                else
                    # Проверяем не только текст Inst, но и происхождение самой версии.
                    local policy
                    policy=$(apt-cache policy "$p") || return 1
                    if [[ $tail == *deb.xanmod.org* || $tail == *XanMod* || $tail == *xanmod* ]] ||
                        awk -v v="$ver" '
                          $1=="***" {active=($2==v);next}
                          NF==2 && $2 ~ /^-?[0-9]+$/ {active=($1==v);next}
                          active && /https?:\/\/deb\.xanmod\.org([\/[:space:]]|$)/ {bad=1}
                          END{exit !bad}' <<< "$policy"; then
                        warn "Посторонняя зависимость XanMod: $p"; return 1
                    fi
                fi
                PLAN_ARGS+=("$p=$ver"); PLAN_PACKAGES+=("$p")
                [[ $p != linux-image-*xanmod* ]] || PLAN_IMAGES+=("${p#linux-image-}")
                ;;
        esac
    done < "$file"
    return 0
}
check_space(){
    local boot_avail root_avail size initrd image need path
    ((${#PLAN_IMAGES[@]})) || return 0
    initrd=$(stat -Lc %s "/boot/initrd.img-$RUNNING"); image=$(stat -Lc %s "/boot/vmlinuz-$RUNNING")
    # Запас на каждый новый образ; оценка, а не гарантия точного размера.
    need=$(( (initrd + image + 64*1024*1024)*${#PLAN_IMAGES[@]} / 1024 ))
    ((need>=196608)) || need=196608
    boot_avail=$(df -Pk /boot | awk 'END{print $4}')
    [[ $boot_avail =~ ^[0-9]+$ ]] && ((boot_avail>=need)) || die "Недостаточно места в /boot: нужно не менее $((need/1024)) МиБ."
    for path in / /usr /var /var/cache/apt/archives; do
        [[ -d $path ]] || continue
        root_avail=$(df -Pk "$path" | awk 'END{print $4}')
        [[ $root_avail =~ ^[0-9]+$ ]] && ((root_avail>=1048576)) || die "Меньше 1 ГиБ свободного места для $path."
    done
}
# Устанавливаем только отсутствующие штатные утилиты, не меняя загрузчик и ядра.
ensure_dependencies(){
    local cmd pkg line tail ver audit
    local -a missing=() packages=() args=()
    local -A seen=()
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null && continue
        case $cmd in
            gpg) pkg=gpg;;
            curl) pkg=curl;;
            lsinitramfs) pkg=initramfs-tools-core;;
            grub-script-check) pkg=grub-common;;
            update-grub) pkg=grub2-common;;
            *) die "Не найдена обязательная утилита $cmd.";;
        esac
        installed "$pkg" && die "Пакет $pkg установлен, но утилита $cmd отсутствует. Восстановите пакет штатным способом."
        missing+=("$cmd")
        if [[ -z ${seen[$pkg]+x} ]]; then packages+=("$pkg"); seen[$pkg]=1; fi
    done
    ((${#missing[@]})) || return 0
    info "Установка недостающих зависимостей: ${packages[*]}"
    apt-get -o APT::Update::Error-Mode=any -o Acquire::Retries=2 update || die 'Не удалось обновить индексы APT для зависимостей.'
    apt-get -s --no-install-recommends --no-remove install "${packages[@]}" > "$WORK/deps.plan" 2>&1 || { cat "$WORK/deps.plan"; die 'Не удалось разрешить зависимости.'; }
    while IFS= read -r line; do
        case $line in
            'Remv '*|'Purg '*) die "План зависимостей удаляет пакет: $line";;
            'Inst '*)
                pkg=${line#Inst }; pkg=${pkg%% *}; tail=${line#Inst "$pkg" }; pkg=${pkg%:amd64}; pkg=${pkg%:all}
                [[ $pkg =~ ^[a-z0-9][a-z0-9.+-]*$ && $tail == \(* ]] || die "План зависимостей обновляет пакет или не распознан: $line"
                case $pkg in
                    grub-pc*|grub-efi*|grub-ieee1275*|grub-coreboot*|grub-xen*|grub-uboot*|shim*|linux-image*|linux-headers*|linux-xanmod*|linux-generic*|linux-virtual*) die "План зависимостей затрагивает ядро или загрузчик: $pkg";;
                esac
                ver=${tail#\(}; ver=${ver%% *}
                [[ $ver =~ ^[a-zA-Z0-9.+:~_-]+$ ]] || die 'Не распознана версия зависимости.'
                args+=("$pkg=$ver");;
        esac
    done < "$WORK/deps.plan"
    ((${#args[@]})) || die 'APT не предложил установить недостающие зависимости.'
    apt-get -s --no-install-recommends --no-remove install "${args[@]}" > "$WORK/deps.check" 2>&1 || die 'Повторная симуляция зависимостей не прошла.'
    grep -E '^(Inst|Remv|Purg|Conf) ' "$WORK/deps.plan" | sort > "$WORK/deps.plan.sorted" || die 'Пустой план зависимостей.'
    grep -E '^(Inst|Remv|Purg|Conf) ' "$WORK/deps.check" | sort > "$WORK/deps.check.sorted" || die 'Пустой повторный план зависимостей.'
    cmp -s "$WORK/deps.plan.sorted" "$WORK/deps.check.sorted" || die 'План установки зависимостей изменился.'
    APT_STARTED=1
    DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends --no-remove -o DPkg::Lock::Timeout=60 install "${args[@]}" || die 'Ошибка установки зависимостей.'
    audit=$(dpkg --audit) || die 'Ошибка проверки dpkg.'
    [[ -z $audit ]] || die "dpkg требует восстановления: $audit"
    hash -r
    for cmd in "${missing[@]}"; do command -v "$cmd" >/dev/null || die "После установки не найдена утилита $cmd."; done
    APT_STARTED=0
    ok 'Недостающие зависимости установлены.'
}

check_kernel(){
    local k=$1
    [[ -s /boot/vmlinuz-$k && -s /boot/initrd.img-$k && -d /lib/modules/$k && -s /lib/modules/$k/modules.dep ]] || return 1
    lsinitramfs "/boot/initrd.img-$k" > "$WORK/initramfs-list" 2> "$WORK/initramfs-error" || return 1
    [[ -s $WORK/initramfs-list ]] || return 1
    grep -Fq -- "vmlinuz-$k" /boot/grub/grub.cfg && grep -Fq -- "initrd.img-$k" /boot/grub/grub.cfg
}
xanmod_packages(){
    { dpkg-query -W -f='${Package}\t${db:Status-Status}\n' 'linux-xanmod-*' 'linux-image-*xanmod*' 'linux-headers-*xanmod*' 2>/dev/null || :; } |
        while IFS=$'\t' read -r p state; do valid_pkg "$p" && [[ $state == installed || $state == config-files ]] && printf '%s\n' "$p" || :; done | sort -u
}

uninstall_xanmod(){
    local p f n state running owner planline name fingerprint root=/var/backups/xanmodforold
    local -a targets=() remove_plan=() lists=()
    local -A selected=()
    [[ $EUID == 0 ]] || die 'Запустите от имени root.'
    for p in awk grep stat flock dpkg dpkg-query apt-get systemd-detect-virt install mktemp; do command -v "$p" >/dev/null || die "Не найдена утилита $p."; done
    safe_file /run/xanmodforold.lock || die 'Небезопасный файл блокировки.'
    exec 9>/run/xanmodforold.lock; flock -n 9 || die 'Другой установщик XanModForOld уже работает.'
    WORK=$(mktemp -d); trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
    [[ -z $(dpkg --audit) ]] || die 'Сначала завершите незаконченные операции dpkg.'
    check_sources
    for f in "$KEY" "$SOURCE" "$PIN"; do safe_file "$f" && trusted_dir "$(dirname "$f")" || die "Небезопасный путь $f"; done
    if [[ -f $PIN ]]; then grep -Fxq '# Managed by XanModForOld' "$PIN" || die 'Посторонний файл pinning.'; fi
    if [[ -f $KEY ]]; then
        ensure_dependencies gpg
        mkdir -m 700 "$WORK/gnupg"
        fingerprint=$(gpg --homedir "$WORK/gnupg" --batch --with-colons --show-keys "$KEY" | awk -F: '$1=="pub"{p=1;next} $1=="fpr" && p{print $10;p=0}') || die 'Не удалось прочитать ключ.'
        [[ $fingerprint == "$FINGERPRINT" ]] || die 'Не подтверждён ключ XanMod.'
        for p in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
            [[ -f $p && $p != "$SOURCE" ]] || continue
            if grep -Fq "$KEY" "$p"; then die "Ключ используется другой конфигурацией $p"; fi
        done
    fi
    local -a untracked=()
    if [[ -e $PACKAGE_STATE || -L $PACKAGE_STATE ]]; then trusted_dir "$PACKAGE_STATE" || die 'Небезопасный каталог реестра.'; fi
    safe_file "$PACKAGE_MANIFEST" || die 'Небезопасный реестр пакетов.'
    if [[ -f $PACKAGE_MANIFEST ]]; then
        while IFS= read -r p; do valid_pkg "$p" || die 'Некорректный реестр пакетов.'; selected[$p]=1; done < "$PACKAGE_MANIFEST"
    fi
    while IFS= read -r p; do
        [[ -n $p ]] || continue
        if [[ -n ${selected[$p]+x} ]]; then targets+=("$p"); else untracked+=("$p"); fi
    done < <(xanmod_packages)
    if ((${#untracked[@]})); then
        warn 'Пакеты без подтверждённой принадлежности (включая старые установки):'
        printf '  %s\n' "${untracked[@]}"
        local adoption
        read -r -p 'Если ВСЕ перечисленные пакеты принадлежат удаляемой установке, введите DELETE LEGACY: ' adoption </dev/tty || die 'Ввод прерван.'
        [[ $adoption == 'DELETE LEGACY' ]] || die 'Не подтверждена принадлежность пакетов. Системные файлы и пакеты не изменены.'
        for p in "${untracked[@]}"; do selected[$p]=1; targets+=("$p"); done
    fi
    if ((${#targets[@]})); then
        systemd-detect-virt --container --quiet && die 'Удаление ядер внутри контейнера запрещено.'
        running=$(uname -r)
        [[ ${running,,} != *xanmod* ]] || die 'Сначала загрузитесь в рабочее штатное ядро без XanMod.'
        owner=$(dpkg-query -S "/boot/vmlinuz-$running" 2>/dev/null) || die 'Текущее ядро не принадлежит установленному пакету.'
        [[ $owner != *$'\n'* ]] || die 'Неоднозначный владелец текущего ядра.'
        owner=${owner%%: *}
        installed "$owner" && ! valid_pkg "${owner%:amd64}" || die 'Текущее ядро не подтверждено.'
        [[ -s /boot/grub/grub.cfg ]] || die 'Не найден поддерживаемый GRUB (/boot/grub/grub.cfg).'
        ensure_dependencies lsinitramfs grub-script-check
        grub-script-check /boot/grub/grub.cfg && check_kernel "$running" || die 'Не подтверждена загрузка штатного ядра.'
        validate_removal_plan(){
            local line p
            while IFS= read -r line; do
                case $line in
                    'Remv '*|'Purg '*)
                        p=${line#* }; p=${p%% *}; p=${p%:amd64}; p=${p%:all}
                        [[ -n ${selected[$p]+x} ]] || { warn "План затрагивает посторонний пакет: $p"; return 1; };;
                    'Inst '*|'Conf '*) warn "План изменяет посторонние пакеты: $line"; return 1;;
                esac
            done < "$1"
        }
        apt-get -s -o APT::Get::AutomaticRemove=false purge -- "${targets[@]}" > "$WORK/purge.plan" 2>&1 || { cat "$WORK/purge.plan"; die 'Ошибка симуляции удаления.'; }
        validate_removal_plan "$WORK/purge.plan" || die 'Небезопасный план APT.'
        cat "$WORK/purge.plan"
        info "Текущее штатное ядро $running будет сохранено."
    fi
    warn 'Удаляются все обнаруженные пакеты XanMod, собственные APT-файлы, индексы этого репозитория и резервные копии. Другие ядра, пакеты и общие журналы не затрагиваются.'
    ask 'Подтвердите удаление XanMod' || { info 'Удаление отменено.'; return 0; }
    if [[ ! -e $root && ! -L $root ]]; then mkdir -m 700 "$root"; fi
    trusted_dir "$root" && ! mountpoint -q "$root" || die 'Небезопасный каталог копий.'
    BACKUP=$(mktemp -d "$root/uninstall.XXXXXXXX")
    FILES=("$KEY" "$SOURCE" "$PIN"); NAMES=(keyring.gpg xanmod-release.list preferences)
    for n in "${!FILES[@]}"; do f=${FILES[n]}; [[ ! -f $f ]] || cp -a -- "$f" "$BACKUP/${NAMES[n]}"; done
    if ((${#targets[@]})); then
        cp -a /boot/grub/grub.cfg "$BACKUP/grub.cfg"
        cp "$WORK/purge.plan" "$BACKUP/apt-purge.plan"
        apt-get -s -o APT::Get::AutomaticRemove=false purge -- "${targets[@]}" > "$WORK/purge.check" 2>&1 || die 'Повторная симуляция не прошла.'
        validate_removal_plan "$WORK/purge.check" && cmp -s "$WORK/purge.plan" "$WORK/purge.check" || die 'План APT изменился.'
        APT_STARTED=1
        apt-get -y -o APT::Get::AutomaticRemove=false purge -- "${targets[@]}" || die 'APT не завершил удаление.'
        for p in "${targets[@]}"; do
            state=$(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null || :)
            [[ $state != installed && $state != config-files ]] || die "Остался пакет $p"
        done
        [[ $(uname -r) == "$running" ]] && installed "$owner" && grub-script-check /boot/grub/grub.cfg && check_kernel "$running" || die 'Проверка оставшегося ядра не пройдена.'
    fi
    REPO_DIRTY=1
    for f in "${FILES[@]}"; do safe_file "$f" && rm -f -- "$f" || die "Не удалён $f"; done
    if [[ -f $PACKAGE_MANIFEST ]]; then safe_file "$PACKAGE_MANIFEST" && rm -- "$PACKAGE_MANIFEST" || die 'Не удалось удалить реестр.'; fi
    if [[ -d $PACKAGE_STATE ]]; then rmdir "$PACKAGE_STATE" 2>/dev/null || warn 'В каталоге реестра остались нераспознанные файлы.'; fi
    COMMITTED=1
    shopt -s nullglob
    for p in /var/lib/apt/lists/deb.xanmod.org_* /var/lib/apt/lists/partial/deb.xanmod.org_*; do
        safe_file "$p" && rm -- "$p" || die "Не удалён индекс $p"
    done
    shopt -u nullglob
    trusted_dir "$root" && ! mountpoint -q "$root" && rm -rf --one-file-system -- "$root" || die 'Не удалось удалить резервные копии.'
    BACKUP=''
    ok 'XanMod и собственные локальные данные удалены. Перезагрузка не выполнялась.'
}
main(){
    # Главное меню: только при интерактивном запуске без аргументов.
    if [[ $# == 0 && -t 0 ]]; then
        if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
            printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'XanModForOld' 'Установка ядра XanMod' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
        else
            printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'XanModForOld' 'Установка ядра XanMod' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
        fi
        printf '%s\n' '  1. Установить / обновить' '  2. Удалить' '  0. Выход'
        read -r -p 'Выберите действие [0–2]: ' _ui_action || exit 1
        case "$_ui_action" in 1) ;; 2) set -- --uninstall ;; 0) exit 0 ;; *) printf '[ERROR] Неверный выбор.\n' >&2; exit 2 ;; esac
        unset _ui_action
    fi
    
    # Экран установки.
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'XanModForOld' 'Установка ядра XanMod' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'XanModForOld' 'Установка ядра XanMod' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    if [[ ${1:-} == --uninstall ]]; then [[ $# == 1 ]] || die 'Лишние аргументы.'; uninstall_xanmod; return $?; fi
    local override=${1:-} branch=${2:-main} want=0 cpu n p v existing='' f state virt audit keylist line oldmeta chosen=0 pkgver k plan_status expected found=0
    local -a metas=() actual_images=() dkms_modules=() PLAN_ARGS=() PLAN_IMAGES=() PLAN_PACKAGES=() args=()
    [[ $# -le 2 && ( $branch == main || $branch == lts ) ]] || die 'Использование: XanModForOld.sh [x64v1..x64v4] [main|lts]'
    if [[ -n $override ]]; then [[ $override =~ ^x64v([1-4])$ ]] || die 'Неизвестный уровень CPU.'; want=${BASH_REMATCH[1]}; fi
    [[ $EUID == 0 ]] || die 'Запустите от root или через sudo bash.'
    for p in awk grep stat flock dpkg dpkg-query apt-get apt-cache apt-mark systemd-detect-virt df findmnt od install mktemp; do command -v "$p" >/dev/null || die "Не найдена утилита $p. Установите её штатным способом."; done
    [[ $(uname -m) == x86_64 && $(dpkg --print-architecture) == amd64 ]] || die 'Требуется amd64.'
    [[ -r /etc/os-release ]] || die 'Не удалось определить ОС.'
    # Системный root-owned os-release является штатным источником метаданных.
    . /etc/os-release
    [[ ${ID:-} == ubuntu || ${ID:-} == debian ]] || die 'Поддерживаются Ubuntu и Debian.'
    info "ОС: ${PRETTY_NAME:-$ID}; репозиторий XanMod: noble (режим совместимости)."
    warn 'Совместимость noble со старыми Ubuntu/Debian не гарантируется upstream.'
    if systemd-detect-virt --container --quiet; then die 'Контейнерная виртуализация: собственное ядро недоступно.'; fi
    virt=$(systemd-detect-virt || :); info "Виртуализация: ${virt:-не определена}."
    check_secure_boot
    cpu=$(detect_cpu_level) || die 'Не удалось определить CPU flags.'
    info "CPU поддерживает x64v$cpu на всех видимых процессорах."
    ((want<=cpu)) || die "Указанный x64v$want несовместим с CPU."
    safe_file /run/xanmodforold.lock || die 'Небезопасный файл блокировки.'
    exec 9>/run/xanmodforold.lock; flock -n 9 || die 'Другой установщик XanModForOld уже работает.'
    audit=$(dpkg --audit) || die 'Ошибка проверки dpkg.'; [[ -z $audit ]] || die "Незавершённые операции dpkg: $audit"
    RUNNING=$(uname -r)
    [[ -s /boot/grub/grub.cfg ]] || die 'Не найден поддерживаемый GRUB (/boot/grub/grub.cfg).'
    [[ -s /boot/vmlinuz-$RUNNING && -s /boot/initrd.img-$RUNNING && -d /lib/modules/$RUNNING ]] || die 'Нет полного комплекта файлов текущего ядра для отката.'
    local owner
    owner=$(dpkg-query -S "/boot/vmlinuz-$RUNNING" 2>/dev/null) || die 'Текущее ядро не принадлежит установленному Debian-пакету.'
    [[ $owner != *$'\n'* ]] || die 'Неоднозначный владелец текущего ядра.'
    owner=${owner%%: *}; installed "$owner" || die 'Пакет текущего ядра не установлен.'
    WORK=$(mktemp -d); trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
    check_sources
    for f in "$KEY" "$SOURCE" "$PIN"; do safe_file "$f" && trusted_dir "$(dirname "$f")" || die "Небезопасный путь $f"; done
    if [[ -e $PIN ]] && ! grep -Fxq '# Managed by XanModForOld' "$PIN"; then die "Посторонний файл pinning $PIN."; fi
    ensure_dependencies gpg curl lsinitramfs grub-script-check update-grub
    grub-script-check /boot/grub/grub.cfg || die 'Текущая конфигурация GRUB повреждена.'
    check_kernel "$RUNNING" || die 'Текущее ядро не подтверждено как резервное в GRUB/initramfs.'
    if command -v dkms >/dev/null; then
        dkms status > "$WORK/dkms-before" || die 'Не удалось получить статус DKMS.'
        while IFS= read -r line; do
            [[ $line == *", $RUNNING,"* && $line == *': installed'* ]] || continue
            p=${line%%, *}
            if [[ $p != */* ]]; then
                state=${line#*, }; state=${state%%, *}; p="$p/$state"
            fi
            dkms_modules+=("$p")
        done < "$WORK/dkms-before"
        if [[ -s $WORK/dkms-before ]]; then warn 'Обнаружены DKMS-модули; будут проверены модули текущего ядра после установки.'; cat "$WORK/dkms-before"; fi
    fi
    while IFS=$'\t' read -r p state; do
        [[ $state == installed && $p =~ ^linux-xanmod-(lts-|edge-|rt-)?x64v[1-4]$ ]] && metas+=("$p") || :
    done < <(dpkg-query -W -f='${Package}\t${db:Status-Status}\n' 'linux-xanmod-*' 2>/dev/null || :)
    ((${#metas[@]}<=1)) || die "Уже установлено несколько метапакетов: ${metas[*]}. Не добавляю ещё один."
    if ((${#metas[@]})); then
        existing=${metas[0]}; n=${existing: -1}; ((n<=cpu)) || die 'Установленный метапакет выше уровня CPU.'
        [[ $existing != *-edge-* && $existing != *-rt-* ]] || die "Установлена другая ветка $existing; автоматическую миграцию не выполняю."
        if [[ $existing == *-lts-* ]]; then
            [[ $# -lt 2 || $branch == lts ]] || die "Установлена LTS ($existing); переход на MAIN требует ручной миграции."
            branch=lts
        else [[ $branch == main ]] || die "Установлена MAIN ($existing); переход на LTS требует ручной миграции."; fi
        ((want==0 || want==n)) || die "Уже установлен $existing; смена уровня требует ручной миграции."
        want=$n; info "Сохраняю установленный метапакет $existing."
    fi
    local root=/var/backups/xanmodforold
    if [[ ! -e $root && ! -L $root ]]; then mkdir -m 700 "$root"; fi
    trusted_dir "$root" || die 'Небезопасный каталог резервных копий.'
    BACKUP=$(mktemp -d "$root/install.XXXXXXXX")
    FILES=("$KEY" "$SOURCE" "$PIN"); NAMES=(keyring.gpg xanmod-release.list preferences)
    for n in "${!FILES[@]}"; do [[ ! -e ${FILES[n]} ]] || cp -a -- "${FILES[n]}" "$BACKUP/${NAMES[n]}"; done
    cp -a /boot/grub/grub.cfg "$BACKUP/grub.cfg"; printf '%s\n' "$RUNNING" > "$BACKUP/running-kernel"
    [[ ! -f $WORK/dkms-before ]] || cp "$WORK/dkms-before" "$BACKUP/dkms-before"
    info 'Загрузка и проверка ключа XanMod.'
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --connect-timeout 10 --max-time 60 --retry 2 https://dl.xanmod.org/archive.key -o "$WORK/archive.key" || die 'Не удалось получить GPG-ключ.'
    mkdir -m 700 "$WORK/gnupg"
    keylist=$(gpg --homedir "$WORK/gnupg" --batch --with-colons --show-keys "$WORK/archive.key") || die 'Некорректный GPG-ключ.'
    [[ $(awk -F: '$1=="pub"{p=1;next} $1=="fpr" && p{print $10;p=0}' <<< "$keylist") == "$FINGERPRINT" ]] || die 'Отпечаток ключа XanMod не совпадает. Возможна ротация ключа; нужна ручная проверка.'
    gpg --homedir "$WORK/gnupg" --batch --dearmor -o "$WORK/keyring.gpg" "$WORK/archive.key"
    printf 'deb [arch=amd64 signed-by=%s] %s noble main\n' "$KEY" "$REPO" > "$WORK/source"
    cat > "$WORK/pin" <<'PIN_EOF'
# Managed by XanModForOld
Package: linux-xanmod-* linux-image-*xanmod* linux-headers-*xanmod*
Pin: origin "deb.xanmod.org"
Pin-Priority: 500

Package: *
Pin: origin "deb.xanmod.org"
Pin-Priority: -1
PIN_EOF
    REPO_DIRTY=1
    atomic_file "$WORK/keyring.gpg" "$KEY" 0644 && atomic_file "$WORK/source" "$SOURCE" 0644 && atomic_file "$WORK/pin" "$PIN" 0644 || die 'Не удалось установить конфигурацию APT.'
    apt-get -o APT::Update::Error-Mode=any -o Acquire::Retries=2 update || die 'Не удалось обновить индексы APT.'
    if ((want)); then
        p="linux-xanmod-$([[ $branch == lts ]] && printf lts- || :)x64v$want"
        if v=$(candidate "$p"); then chosen=1; else
            if [[ -z $existing && $branch == main && $want == 1 ]] && v=$(candidate linux-xanmod-lts-x64v1); then
                ask 'MAIN x64v1 отсутствует. Установить LTS x64v1?' || die 'Установка отменена.'; p=linux-xanmod-lts-x64v1; chosen=1
            fi
        fi
    else
        for ((n=cpu;n>=1;n--)); do p="linux-xanmod-$([[ $branch == lts ]] && printf lts- || :)x64v$n"; if v=$(candidate "$p"); then chosen=1; break; fi; done
        if ((!chosen)) && [[ $branch == main ]]; then
            for ((n=cpu;n>=1;n--)); do p="linux-xanmod-lts-x64v$n"; if v=$(candidate "$p"); then ask "MAIN недоступен. Установить $p?" || die 'Установка отменена.'; chosen=1; break; fi; done
        fi
    fi
    ((chosen)) || die 'Совместимый пакет выбранной ветки/уровня отсутствует в noble.'
    PACKAGE=$p; pkgver=$v
    info "Выбран $PACKAGE=$pkgver."
    apt-get -s --no-install-recommends --no-remove install "$PACKAGE=$pkgver" > "$BACKUP/apt-plan.txt" 2>&1 || { cat "$BACKUP/apt-plan.txt"; die 'APT не может разрешить зависимости.'; }
    cat "$BACKUP/apt-plan.txt"
    validate_plan "$BACKUP/apt-plan.txt" || die 'Небезопасный план APT.'
    check_space
    # Защитить именно загруженный образ от будущего autoremove.
    apt-mark manual "$owner" || die 'Не удалось защитить текущее ядро от autoremove.'
    args=("$PACKAGE=$pkgver" "${PLAN_ARGS[@]}")
    # Повторная симуляция непосредственно перед установкой: отклоняем изменение плана.
    apt-get -s --no-install-recommends --no-remove install "${args[@]}" > "$BACKUP/apt-plan-final.txt" 2>&1 || die 'Повторная симуляция APT не прошла.'
    grep -E '^(Inst|Remv|Purg|Conf) ' "$BACKUP/apt-plan.txt" | sort > "$WORK/plan1" || [[ ${PIPESTATUS[0]} == 1 ]]
    grep -E '^(Inst|Remv|Purg|Conf) ' "$BACKUP/apt-plan-final.txt" | sort > "$WORK/plan2" || [[ ${PIPESTATUS[0]} == 1 ]]
    cmp -s "$WORK/plan1" "$WORK/plan2" || die 'План APT изменился; повторите установку после проверки.'
    validate_plan "$BACKUP/apt-plan-final.txt" || die 'Повторный план APT небезопасен.'
    # Реестр фиксирует только пакеты, которых не было до операции, плюс ранее управляемые.
    xanmod_packages > "$WORK/packages.before" || die 'Не удалось получить список пакетов.'
    if [[ -e $PACKAGE_STATE || -L $PACKAGE_STATE ]]; then trusted_dir "$PACKAGE_STATE" || die 'Небезопасный каталог реестра.'; fi
    safe_file "$PACKAGE_MANIFEST" || die 'Небезопасный реестр пакетов.'
    if [[ -f $PACKAGE_MANIFEST ]]; then
        while IFS= read -r p; do valid_pkg "$p" || die 'Некорректный реестр пакетов.'; done < "$PACKAGE_MANIFEST"
    fi
    APT_STARTED=1
    DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends --no-remove -o DPkg::Lock::Timeout=60 install "${args[@]}" || die 'Ошибка установки ядра.'
    installed "$PACKAGE" || die 'Метапакет не установлен.'
    audit=$(dpkg --audit) || die 'Ошибка dpkg после установки.'; [[ -z $audit ]] || die "dpkg требует восстановления: $audit"
    # Из зависимости установленного метапакета извлекаем точные версии образа.
    while IFS= read -r p; do [[ $p != linux-image-*xanmod* ]] || actual_images+=("${p#linux-image-}"); done < <(dpkg-query -W -f='${Depends}\n' "$PACKAGE" | grep -oE 'linux-image-[a-zA-Z0-9.+~-]*xanmod[a-zA-Z0-9.+~-]*' | sort -u)
    ((${#actual_images[@]})) || die 'Не удалось определить версию образа из зависимостей метапакета.'
    grub-script-check /boot/grub/grub.cfg || die 'Конфигурация GRUB после установки некорректна.'
    check_kernel "$RUNNING" || die 'Резервное текущее ядро не подтверждено после установки.'
    for k in "${actual_images[@]}"; do
        installed "linux-image-$k" && check_kernel "$k" || die "Не подтверждены образ, модули, initramfs или GRUB для $k."
        installed "linux-headers-$k" && [[ -e /lib/modules/$k/build/Makefile ]] || die "Не подтверждены заголовки $k."
        if ((${#dkms_modules[@]})); then
            dkms status -k "$k" > "$BACKUP/dkms-$k.txt" || die "Ошибка проверки DKMS для $k."
            for p in "${dkms_modules[@]}"; do
                awk -v m="$p" -v k="$k" 'BEGIN{old=m; sub(/\//,", ",old)} (index($0,m ", " k ",")==1 || index($0,old ", " k ",")==1) && /: installed/{ok=1} END{exit !ok}'  "$BACKUP/dkms-$k.txt" || die "DKMS $p не установлен для $k."
            done
        fi
        ok "Проверено ядро $k (образ, модули, заголовки, initramfs, GRUB)."
    done
    xanmod_packages > "$WORK/packages.after" || die 'Не удалось получить итоговый список пакетов.'
    { [[ ! -f $PACKAGE_MANIFEST ]] || cat "$PACKAGE_MANIFEST"; comm -13 "$WORK/packages.before" "$WORK/packages.after"; } | sort -u > "$WORK/packages.manifest" || die 'Не удалось создать реестр пакетов.'
    if [[ ! -e $PACKAGE_STATE ]]; then mkdir -m 700 -- "$PACKAGE_STATE" || die 'Не удалось создать каталог реестра.'; fi
    trusted_dir "$PACKAGE_STATE" && atomic_file "$WORK/packages.manifest" "$PACKAGE_MANIFEST" 0600 || die 'Не удалось сохранить реестр пакетов.'
    COMMITTED=1
    ok "Установка $PACKAGE завершена. Рабочее ядро $RUNNING сохранено."
    rm -rf --one-file-system -- "$BACKUP" || die 'Не удалось удалить временную копию миграции.'
    BACKUP=''
    warn 'Перед перезагрузкой убедитесь, что доступна консоль провайдера и GRUB позволяет выбрать предыдущее ядро. Загрузку нового ядра до reboot гарантировать нельзя.'
    info 'Перезагрузка только вручную. После неё проверьте uname -r.'
}
if [[ ${BASH_SOURCE[0]-$0} == "$0" ]]; then main "$@"; fi
