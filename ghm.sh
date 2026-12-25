#!/usr/bin/env bash
# ghm - кілька акаунтів GitHub в одному терміналі (Termux, Ubuntu, macOS, WSL...)
#
#   ghm <акаунт> <файл> [коментар]
#
# Довідка: ghm help

set -euo pipefail

# ───────────── Налаштування ─────────────
# Стандартний коментар. Змінити на своєму пристрої: ghm msg "шаблон"
# {files} - назви файлів, {date} - дата, {host} - пристрій
DEFAULT_MSG='Update {files} ({date})'

CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/ghm"
CONF="$CONF_DIR/accounts"
KEY_DIR="$HOME/.ssh"
RESERVED=" add list ls rm remove clone link key test msg install update help "

# Назви файлів сприймаємо буквально (щоб працювали файли з [] чи * у назві)
export GIT_LITERAL_PATHSPECS=1
# bash 5.2+: щоб символ & у назві файлу не псував коментар
shopt -u patsub_replacement 2>/dev/null || true

# ───────────── Допоміжне ─────────────
if [ -t 1 ]; then
  R=$'\033[31m' G=$'\033[32m' Y=$'\033[33m' B=$'\033[1m' N=$'\033[0m'
else
  R='' G='' Y='' B='' N=''
fi
ok()   { printf '%s\n' "${G}✔${N} $*"; }
info() { printf '%s\n' "$*"; }
warn() { printf '%s\n' "${Y}!${N} $*" >&2; }
die()  { printf '%s\n' "${R}✘${N} $*" >&2; exit 1; }

is_termux() { case "${PREFIX:-}" in *com.termux*) return 0 ;; *) return 1 ;; esac; }

# Запуск від root: напряму, якщо вже root, інакше через sudo/doas
as_root() {
  if [ "$(id -u)" = 0 ]; then "$@"
  elif command -v sudo >/dev/null 2>&1; then sudo "$@"
  elif command -v doas >/dev/null 2>&1; then doas "$@"
  else warn "Потрібні права root, але немає sudo"; return 1
  fi
}

# Перевіряємо запуском, а не лише наявністю: у Termux після часткового
# оновлення програма може бути, але не запускатися ("CANNOT LINK EXECUTABLE")
missing_tools() {
  local out=''
  git --version >/dev/null 2>&1 || out="$out git"
  ssh -V >/dev/null 2>&1 || out="$out ssh"
  command -v ssh-keygen >/dev/null 2>&1 || out="$out ssh-keygen"
  printf '%s' "${out# }"
}

install_packages() {
  local has="command -v"
  if is_termux; then
    # Termux не підтримує часткових оновлень: спершу оновлюємо все
    pkg upgrade -y
    pkg install -y git openssh
  elif $has apt-get >/dev/null 2>&1; then  as_root apt-get update || true
                                           as_root apt-get install -y git openssh-client
  elif $has dnf >/dev/null 2>&1; then      as_root dnf install -y git openssh-clients
  elif $has yum >/dev/null 2>&1; then      as_root yum install -y git openssh-clients
  elif $has pacman >/dev/null 2>&1; then   as_root pacman -S --needed --noconfirm git openssh
  elif $has zypper >/dev/null 2>&1; then   as_root zypper --non-interactive install git openssh
  elif $has apk >/dev/null 2>&1; then      as_root apk add git openssh
  elif $has brew >/dev/null 2>&1; then     brew install git openssh
  else warn "Не знаю, яким менеджером пакетів тут користуватись"; return 1
  fi
}

# Перевіряє git і ssh; чого немає - встановлює
need_tools() {
  local miss; miss="$(missing_tools)"
  [ -n "$miss" ] || return 0
  warn "Немає або не запускається: $miss. Встановлюю..."
  install_packages >&2 || true
  hash -r
  miss="$(missing_tools)"
  [ -z "$miss" ] || die "Досі не працює: $miss. Встанови git та openssh вручну й спробуй ще раз"
  ok "git і ssh встановлено" >&2
}

conf_get() { git config -f "$CONF" --get "account.$1.$2" 2>/dev/null || true; }
conf_set() { git config -f "$CONF" "account.$1.$2" "$3"; }

aliases() {
  [ -f "$CONF" ] || return 0
  git config -f "$CONF" --name-only --get-regexp '^account\..*\.user$' 2>/dev/null |
    sed 's/^account\.//; s/\.user$//' || true
}

# Завантажує акаунт у змінні ACC_* і готує git працювати від його імені
load_account() {
  local a="${1:-}"
  [ -n "$a" ] || die "Вкажи акаунт. Список: ghm list"
  ACC="$a"
  case "$a" in *[!A-Za-z0-9_-]*) ACC_USER='' ;; *) ACC_USER="$(conf_get "$a" user)" ;; esac
  if [ -z "$ACC_USER" ]; then
    local all; all="$(aliases | tr '\n' ' ')"
    all="${all% }"
    die "Немає акаунта '$a'. Є: ${all:-(жодного)}. Додати: ghm add <скорочення>"
  fi
  ACC_NAME="$(conf_get "$a" name)"
  ACC_EMAIL="$(conf_get "$a" email)"
  ACC_KEY="$(conf_get "$a" key)"
  [ -f "$ACC_KEY" ] || die "Не знайдено ключ $ACC_KEY. Створити заново: ghm add $a"

  SSH_CMD="ssh -i $(printf '%q' "$ACC_KEY") -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
  export GIT_SSH_COMMAND="$SSH_CMD"
  export GIT_AUTHOR_NAME="$ACC_NAME" GIT_AUTHOR_EMAIL="$ACC_EMAIL"
  export GIT_COMMITTER_NAME="$ACC_NAME" GIT_COMMITTER_EMAIL="$ACC_EMAIL"
}

# Під яким користувачем GitHub бачить цей ключ (порожньо, якщо не пускає)
github_login() {
  ssh -i "$1" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=15 -T git@github.com 2>&1 </dev/null |
    sed -n 's/^Hi \([^!]*\)!.*/\1/p' || true
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# repo | owner/repo | будь-яке посилання GitHub  ->  owner/repo
repo_slug() {
  local r="$1"
  case "$r" in
    *github.com[:/]*) r="${r#*github.com}"; r="${r#?}" ;;
    *://*|*@*:*) die "Це не репозиторій GitHub: $1" ;;
  esac
  r="${r%/}"; r="${r%.git}"
  case "$r" in
    */*/*|/*|'') die "Не розумію назву репозиторію: $1" ;;
    */*) ;;
    *) r="$ACC_USER/$r" ;;
  esac
  printf '%s' "$r"
}

# Запам'ятати акаунт у репозиторії, щоб і звичайні git pull/push працювали від нього
bind_repo() {
  git -C "$1" config core.sshCommand "$SSH_CMD"
  git -C "$1" config user.name "$ACC_NAME"
  git -C "$1" config user.email "$ACC_EMAIL"
}

require_repo() {
  local out
  out="$(LC_ALL=C git rev-parse --is-inside-work-tree 2>&1)" && [ "$out" = true ] && return 0
  case "$out" in
    *"dubious ownership"*)
      die "Git не довіряє цій папці (типово для /sdcard). Дозволити:
  git config --global --add safe.directory \"$PWD\"" ;;
  esac
  die "Тут немає git-репозиторію. Варіанти:
  ghm clone $ACC <репозиторій>   - завантажити репозиторій з GitHub
  ghm link  $ACC <репозиторій>   - прив'язати цю папку до репозиторію"
}

# ───────────── Команди ─────────────
cmd_help() {
  cat <<EOF
${B}ghm${N} - кілька акаунтів GitHub в одному терміналі

${B}Закинути файл${N} (commit + push), з папки репозиторію:
  ghm <акаунт> <файл> [коментар]
  ghm work main.py                     коментар за замовчуванням
  ghm work main.py "виправив баг"      свій коментар
  ghm work a.txt b.txt -m "два файли"  кілька файлів
  ghm work .                           усе в поточній папці

${B}Якщо файл на GitHub теж змінився${N} (напр. з іншого пристрою)
  ghm work main.py           зупиниться і нічого не перезапише
  ghm work main.py -f        жорстка заміна: на GitHub буде твоя версія файлу
  ghm work main.py --merge   злити обидві версії

${B}Акаунти${N}
  ghm add <скорочення>      додати акаунт (або змінити наявний)
  ghm list                  список акаунтів
  ghm test [скорочення]     перевірити доступ до GitHub
  ghm key <скорочення>      показати публічний ключ
  ghm rm <скорочення>       прибрати акаунт

${B}Репозиторії${N}
  ghm clone <акаунт> <репозиторій> [папка]
  ghm link <акаунт> [репозиторій]      прив'язати поточну папку
  Репозиторій: назва, власник/назва або посилання.

${B}Інше${N}
  ghm msg ["шаблон"]        показати або змінити стандартний коментар
                            {files} - файли, {date} - дата, {host} - пристрій
  ghm update                оновити ghm з GitHub
EOF
}

cmd_add() {
  local a="${1:-}" user name email key id def
  [ -n "$a" ] || read -rp "Скорочення для акаунта (напр. work): " a
  case "$a" in ''|*[!A-Za-z0-9_-]*) die "Скорочення: лише латинські літери, цифри, - та _" ;; esac
  case "$RESERVED" in *" $a "*) die "'$a' - це команда ghm, вибери інше скорочення" ;; esac

  def="$(conf_get "$a" user)"
  read -rp "Логін на GitHub${def:+ [$def]}: " user; user="${user:-$def}"
  case "$user" in ''|*[!A-Za-z0-9_-]*) die "Некоректний логін GitHub" ;; esac

  def="$(conf_get "$a" name)"; def="${def:-$user}"
  read -rp "Ім'я в комітах [$def]: " name; name="${name:-$def}"

  def="$(conf_get "$a" email)"
  if [ -z "$def" ]; then
    # Прихована адреса GitHub: коміти зараховуються акаунту, а пошту не видно
    id=''
    if command -v curl >/dev/null 2>&1; then
      id="$(curl -fsS -m 8 "https://api.github.com/users/$user" 2>/dev/null |
        sed -n 's/^ *"id": *\([0-9][0-9]*\).*/\1/p' | head -n 1)" || id=''
    fi
    def="${id:+$id+}$user@users.noreply.github.com"
  fi
  read -rp "Email у комітах [$def]: " email; email="${email:-$def}"

  def="$(conf_get "$a" key)"; def="${def:-$KEY_DIR/ghm_$a}"
  read -rp "SSH-ключ (Enter - $([ -f "$def" ] && echo "наявний" || echo "створити новий") $def): " key
  key="${key:-$def}"
  case "$key" in "~/"*) key="$HOME/${key#\~/}" ;; esac
  key="${key%.pub}"

  mkdir -p "$KEY_DIR" "$CONF_DIR"; chmod 700 "$KEY_DIR"
  if [ ! -f "$key" ]; then
    [ "$key" = "$def" ] || die "Немає такого файлу: $key"
    ssh-keygen -q -t ed25519 -N '' -C "ghm-$a@$(uname -n)" -f "$key"
    ok "Створено ключ $key"
  fi
  [ -f "$key.pub" ] || ssh-keygen -y -f "$key" >"$key.pub"

  conf_set "$a" user "$user"
  conf_set "$a" name "$name"
  conf_set "$a" email "$email"
  conf_set "$a" key "$key"
  chmod 600 "$CONF"
  ok "Акаунт '$a' збережено"

  if [ "$(lower "$(github_login "$key")")" = "$(lower "$user")" ]; then
    ok "GitHub уже знає цей ключ. Готово!"
    return 0
  fi

  info ""
  info "${B}Додай цей ключ на GitHub${N} (увійшовши як $user):"
  info "  https://github.com/settings/ssh/new"
  info ""
  cat "$key.pub"
  info ""
  read -rp "Коли додаси - натисни Enter, і я перевірю... " _ || true
  cmd_test "$a"
}

cmd_list() {
  local a found=''
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    found=1
    printf '%s%-12s%s %s <%s>\n' "$B" "$a" "$N" "$(conf_get "$a" user)" "$(conf_get "$a" email)"
  done <<EOF
$(aliases)
EOF
  [ -n "$found" ] || info "Акаунтів ще немає. Додати: ghm add <скорочення>"
}

cmd_test() {
  local a login bad=0
  if [ $# -eq 0 ]; then
    for a in $(aliases); do ( cmd_test "$a" ) || bad=1; done
    return "$bad"
  fi
  load_account "$1"
  login="$(github_login "$ACC_KEY")"
  if [ -z "$login" ]; then
    die "$1: GitHub не прийняв ключ (або немає інтернету). Показати ключ: ghm key $1"
  elif [ "$(lower "$login")" != "$(lower "$ACC_USER")" ]; then
    die "$1: ключ належить '$login', а не '$ACC_USER'. Додай ключ до правильного акаунта: ghm key $1"
  fi
  ok "$1: доступ є, GitHub бачить тебе як $login"
}

cmd_key() {
  load_account "${1:-}"
  cat "$ACC_KEY.pub"
}

cmd_rm() {
  load_account "${1:-}"
  git config -f "$CONF" --remove-section "account.$1"
  ok "Акаунт '$1' прибрано"
  info "Ключ залишився: $ACC_KEY (на GitHub: https://github.com/settings/keys)"
}

cmd_clone() {
  load_account "${1:-}"
  [ -n "${2:-}" ] || die "Вкажи репозиторій: ghm clone $1 <репозиторій>"
  local slug dir
  slug="$(repo_slug "$2")"
  dir="${3:-${slug#*/}}"
  git clone "git@github.com:$slug.git" "$dir" || die "Не вдалося клонувати $slug"
  bind_repo "$dir"
  ok "Готово: $dir (акаунт $1)"
}

cmd_link() {
  load_account "${1:-}"
  local slug='' url='' fresh='' refs branch
  if [ -n "${2:-}" ]; then
    slug="$(repo_slug "$2")"
    url="git@github.com:$slug.git"
    refs="$(git ls-remote --symref "$url" HEAD)" ||
      die "Немає доступу до $slug. Спершу створи репозиторій: https://github.com/new"
    if ! git rev-parse --git-dir >/dev/null 2>&1; then
      git init -q
      require_repo
      fresh=1
      branch="$(printf '%s\n' "$refs" | sed -n 's#^ref: refs/heads/\([^[:space:]]*\).*#\1#p')"
      git symbolic-ref HEAD "refs/heads/${branch:-main}"
    fi
  fi
  require_repo
  if [ -z "$url" ]; then
    # Репозиторій не вказано: лише переводимо наявний origin на SSH
    url="$(git config --get remote.origin.url || true)"
    [ -n "$url" ] || die "Тут немає origin. Вкажи репозиторій: ghm link $1 <репозиторій>"
    slug="$(repo_slug "$url")"
    url="git@github.com:$slug.git"
  fi
  if git config --get remote.origin.url >/dev/null; then
    git remote set-url origin "$url"
  else
    git remote add origin "$url"
  fi
  bind_repo .
  ok "${fresh:+Створено репозиторій. }Папку прив'язано до $slug (акаунт $1)"
}

# ── Коли на GitHub є коміти, яких немає тут (вже отримані у FETCH_HEAD) ──
# Ці функції користуються змінними cmd_push: files, given, msg, committed, branch

# Імена файлів, що відрізняються: diff_names <було> <стало> [-- шляхи]
diff_names() {
  git -c core.quotePath=false diff-tree -r --no-renames --name-only "$@" | LC_ALL=C sort
}

# diff-tree --raw -z  ->  формат для update-index. "keep" - не видаляти файлів
to_index() {
  local meta path mode sha
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    read -r _ mode _ sha _ <<EOF
$meta
EOF
    [ "${1:-}" = keep ] && [ "$mode" = 000000 ] && continue
    printf '%s %s\t%s\0' "$mode" "$sha" "$path"
  done
}

# Готує OURS_TREE: стан GitHub, у якому змінені тут файли замінено на місцеві.
# CLASH - файли, змінені і тут, і на GitHub (по-різному)
build_tree() {
  REMOTE="$(git rev-parse FETCH_HEAD)"
  local base idx
  base="$(git merge-base HEAD "$REMOTE")" || base="$(git hash-object -t tree /dev/null)"
  idx="$(git rev-parse --absolute-git-dir)/ghm-index.$$"
  GIT_INDEX_FILE="$idx" git read-tree "$REMOTE"
  {
    git diff-tree -r -z --no-renames --raw "$base" HEAD | to_index
    if [ "${1:-}" = force ]; then
      # Вказані файли беремо звідси, навіть якщо тут вони давно не змінювались
      git diff-tree -r -z --no-renames --raw "$REMOTE" HEAD -- "${files[@]}" | to_index keep
    fi
  } | GIT_INDEX_FILE="$idx" git update-index --add --replace -z --index-info
  OURS_TREE="$(GIT_INDEX_FILE="$idx" git write-tree)"
  rm -f "$idx"
  CLASH="$(LC_ALL=C comm -12 <(diff_names "$REMOTE" "$OURS_TREE") <(diff_names "$base" "$REMOTE"))"
}

indent() { printf '%s\n' "$1" | sed 's/^/    /'; }

# Без прапорця: якщо той самий файл змінено і там, і тут - зупиняємось
check_overlap() {
  build_tree
  [ -z "$CLASH" ] && return 0
  die "Ці файли на GitHub відрізняються від твоїх:
$(indent "$CLASH")
  Нічого не відправлено, твій коміт збережено локально. Повтори команду з прапорцем:
    -f        замінити їх на GitHub твоїми
    --merge   злити обидві версії"
}

# --merge або зміни в різних файлах: ставимо свої коміти поверх GitHub
put_on_top() {
  local out bad
  info "На GitHub є новіші зміни, підтягую..."
  if ! out="$(LC_ALL=C git rebase --autostash FETCH_HEAD 2>&1)"; then
    bad="$(git -c core.quotePath=false diff --name-only --diff-filter=U 2>/dev/null || true)"
    git rebase --abort >/dev/null 2>&1 || true
    [ -n "$bad" ] || { printf '%s\n' "$out" >&2; die "Не вдалося підтягнути зміни. Твій коміт збережено локально"; }
    die "Не вдалося злити автоматично, змінено ті самі рядки:
$(indent "$bad")
  Нічого не відправлено, твій коміт збережено локально. Варіанти:
    замінити на GitHub своїми: та сама команда з -f
    злити вручну: ghm link $ACC && git pull --rebase origin $branch"
  fi
  case "$out" in *"resulted in conflicts"*) warn "$out" ;; esac
}

# -f: на GitHub будуть твої версії файлів. Це новий коміт поверх наявних,
# тож історія на GitHub зберігається і стару версію можна дістати
replace_remote() {
  local other text new out
  build_tree force
  other="$(LC_ALL=C comm -23 <(printf '%s\n' "$CLASH") <(diff_names "$REMOTE" "$OURS_TREE" -- "${files[@]}"))"
  [ -z "$other" ] || die "У твоїх невідправлених комітах є й інші файли, що відрізняються від GitHub:
$(indent "$other")
  Нічого не відправлено. Додай їх до команди або вкажи крапку (усе в папці)"

  if [ "$OURS_TREE" = "$(git rev-parse "$REMOTE^{tree}")" ]; then
    new="$REMOTE"
  else
    if [ -n "$given" ] || [ -n "$committed" ]; then text="$msg"; else text="$(git log -1 --format=%B)"; fi
    if [ "$(git rev-list --count "$REMOTE..HEAD")" -gt 1 ]; then
      text="$text

$(git log --format='- %s' "$REMOTE..HEAD")"
    fi
    new="$(printf '%s\n' "$text" | git commit-tree "$OURS_TREE" -p "$REMOTE")"
  fi
  out="$(LC_ALL=C git reset --keep "$new" 2>&1)" || {
    printf '%s\n' "$out" >&2
    die "Заважають незакомічені зміни в інших файлах. Нічого не відправлено. Додай ці файли до команди"
  }
  [ -z "$CLASH" ] || { info "Замінюю на GitHub твоїми версіями:"; indent "$CLASH"; }
}

# Головне: ghm <акаунт> <файл...> [коментар] [-f | --merge]
cmd_push() {
  load_account "$1"; shift
  require_repo

  local msg='' given='' committed='' mode='' free='' files here url branch out names
  files=() here=()   # here - без файлів, видалення яких уже закомічено
  while [ $# -gt 0 ]; do
    case "$1" in
      -m|--message)
        [ $# -ge 2 ] || die "Після $1 має бути коментар"
        given="$2"; free=''; shift 2; continue ;;
      -f|--force)
        [ "$mode" != merge ] || die "Вибери щось одне: -f або --merge"
        mode=force; shift; continue ;;
      --merge)
        [ "$mode" != force ] || die "Вибери щось одне: -f або --merge"
        mode=merge; shift; continue ;;
    esac
    if [ -n "$free" ]; then
      given="$given $1"; shift   # продовження коментаря без лапок
    elif [ -e "$1" ] || [ -L "$1" ] || git ls-files --error-unmatch -- "$1" >/dev/null 2>&1; then
      files+=("$1"); here+=("$1"); shift
    elif git cat-file -e "@{u}:./$1" 2>/dev/null; then
      files+=("$1"); shift
    elif [ ${#files[@]} -gt 0 ] && [ -z "$given" ]; then
      # Не файл - отже, звідси починається коментар
      given="$1"; free=1; shift
    else
      die "Немає такого файлу: $1"
    fi
  done
  msg="$given"
  [ ${#files[@]} -gt 0 ] || die "Вкажи файл: ghm $ACC <файл> [коментар]  (крапка = усе в папці)"

  local gd; gd="$(git rev-parse --absolute-git-dir)"
  if [ -d "$gd/rebase-merge" ] || [ -d "$gd/rebase-apply" ] || [ -f "$gd/MERGE_HEAD" ]; then
    die "Тут є незавершене злиття. Скасувати його (твій коміт залишиться):
  git $([ -f "$gd/MERGE_HEAD" ] && echo merge || echo rebase) --abort"
  fi
  branch="$(git symbolic-ref --quiet --short HEAD)" || die "Ти не на гілці. Перейди: git checkout <гілка>"
  url="$(git config --get remote.origin.url || true)"
  [ -n "$url" ] || die "Репозиторій не прив'язано до GitHub. Прив'язати: ghm link $ACC <репозиторій>"
  case "$url" in
    *github.com[:/]*) ;;
    *) die "origin веде не на GitHub: $url" ;;
  esac
  # https-посилання на льоту перетворюємо на SSH, щоб працював ключ акаунта
  local slug; slug="$(repo_slug "$url")"
  local g; g=(git -c "url.git@github.com:$slug.git.insteadOf=$url")

  if [ -z "$msg" ]; then
    names="$(printf '%s, ' "${files[@]}")"; names="${names%, }"
    [ "$names" = . ] && names="$(basename "$PWD")"
    msg="$(default_msg)"
    msg="${msg//\{files\}/$names}"
    msg="${msg//\{date\}/$(date '+%Y-%m-%d %H:%M')}"
    msg="${msg//\{host\}/$(uname -n)}"
  fi

  if [ ${#here[@]} -gt 0 ]; then
    git add -A -- "${here[@]}" || die "Не вдалося додати файли"
  fi
  if [ ${#here[@]} -eq 0 ] || git diff --cached --quiet -- "${here[@]}"; then
    info "Змін у файлах немає, перевіряю, чи є що відправити..."
  else
    git commit -q -m "$msg" -- "${here[@]}" || die "Не вдалося зробити коміт"
    committed=1
    ok "Коміт: $msg"
    git -c core.quotePath=false show --stat --format= HEAD
  fi

  if ! out="$(LC_ALL=C "${g[@]}" push -u origin "$branch" 2>&1)"; then
    case "$out" in
      *"fetch first"*|*"non-fast-forward"*)
        # На GitHub є новіші коміти (напр. з іншого пристрою)
        "${g[@]}" fetch -q origin "$branch" || die "Не вдалося отримати зміни"
        case "$mode" in
          force) replace_remote ;;
          merge) put_on_top ;;
          *)     check_overlap; put_on_top ;;
        esac
        out="$(LC_ALL=C "${g[@]}" push -u origin "$branch" 2>&1)" || { printf '%s\n' "$out" >&2; die "Push не вдався"; }
        ;;
      *"Repository not found"*|*"Permission to "*|*"Permission denied"*)
        printf '%s\n' "$out" >&2
        # Схоже на не той акаунт: прибираємо коміт, щоб не лишився чужий автор
        if [ -n "$committed" ]; then
          if git rev-parse --verify -q HEAD~1 >/dev/null; then
            git reset -q --soft HEAD~1
          else
            git update-ref -d HEAD
          fi
          warn "Коміт скасовано, твої файли не змінено"
        fi
        die "Акаунт '$ACC' ($ACC_USER) не має доступу до $slug. Не той акаунт? Перевірити: ghm test $ACC" ;;
      *)
        printf '%s\n' "$out" >&2
        die "Push не вдався (коміт збережено локально). Перевірити доступ: ghm test $ACC" ;;
    esac
  fi
  case "$out" in
    *"Everything up-to-date"*) ok "Усе вже на GitHub" ;;
    *) ok "Відправлено як ${B}$ACC_USER${N}: https://github.com/$slug (гілка $branch)" ;;
  esac
}

default_msg() {
  local m; m="$(git config -f "$CONF" --get settings.message 2>/dev/null || true)"
  printf '%s' "${m:-$DEFAULT_MSG}"
}

cmd_msg() {
  if [ $# -gt 0 ]; then
    mkdir -p "$CONF_DIR"
    git config -f "$CONF" settings.message "$*"
  fi
  info "Стандартний коментар: $(default_msg)"
}

# Папка, де лежить сам ghm (тобто клонований репозиторій)
self_dir() { cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd; }

# Ставить у PATH маленьку команду, яка запускає скрипт із цієї папки,
# тому після git pull / ghm update перевстановлювати нічого не треба
cmd_install() {
  local src dir rc
  src="$(self_dir)/ghm.sh"
  if is_termux; then dir="$PREFIX/bin"; else dir="$HOME/.local/bin"; fi
  mkdir -p "$dir"
  printf '#!%s\nexec %q %q "$@"\n' "$(command -v bash)" "$(command -v bash)" "$src" >"$dir/ghm.tmp"
  chmod 755 "$dir/ghm.tmp"
  mv -f "$dir/ghm.tmp" "$dir/ghm"
  ok "Команду ghm встановлено (папку $(dirname "$src") не видаляй)"
  case ":$PATH:" in
    *":$dir:"*) ;;
    *)
      case "${SHELL:-}" in */zsh) rc="$HOME/.zshrc" ;; *) rc="$HOME/.bashrc" ;; esac
      if ! grep -qs '# ghm$' "$rc"; then
        printf '\nexport PATH="$HOME/.local/bin:$PATH" # ghm\n' >>"$rc"
      fi
      warn "Додав $dir у PATH ($rc). Відкрий новий термінал" ;;
  esac
  [ -n "$(aliases)" ] || info "Далі: ghm add <скорочення>"
}

cmd_update() {
  local dir; dir="$(self_dir)"
  [ -e "$dir/.git" ] || die "$dir - не git-репозиторій, оновлювати нізвідки"
  git -C "$dir" pull --ff-only || die "Не вдалося оновити. Якщо ти змінював файли в $dir, спершу закоміть їх"
  ok "ghm оновлено"
}

# ───────────── Старт ─────────────
cmd="${1:-help}"
case "$cmd" in help|-h|--help) cmd_help; exit 0 ;; esac
need_tools
case "$cmd" in
  add)       shift; cmd_add "$@" ;;
  list|ls)   cmd_list ;;
  rm|remove) shift; cmd_rm "$@" ;;
  test)      shift; cmd_test "$@" ;;
  key)       shift; cmd_key "$@" ;;
  clone)     shift; cmd_clone "$@" ;;
  link)      shift; cmd_link "$@" ;;
  msg)       shift; cmd_msg "$@" ;;
  install)   cmd_install ;;
  update)    cmd_update; exit 0 ;;
  *)         cmd_push "$@" ;;
esac
