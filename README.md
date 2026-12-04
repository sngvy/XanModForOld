# XanModForOld

## Описание

Установка ядра XanMod из репозитория noble с проверкой возможностей CPU, совместимости APT, initramfs, GRUB и DKMS. Недостающие утилиты устанавливаются из настроенных источников APT без удаления или обновления установленных пакетов.

Поддерживаемые системы: Ubuntu/Debian amd64; root, GRUB. Не для контейнеров; совместимость noble со старыми версиями ОС не гарантируется.

## Установка

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/XanModForOld/main/XanModForOld.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s")'
```

После установки перезагрузите VPS вручную, предварительно обеспечив доступ к консоли.

Дополнительные параметры запуска:

- `x64v1`–`x64v4` — первый позиционный аргумент, уровень CPU вручную.
- `main` / `lts` — второй позиционный аргумент, ветка ядра (например, `x64v3 lts`).

## Настройка

- **Переход на LTS:** если подходящее ядро MAIN недоступно и предложен вариант LTS, подтвердить установку либо отменить её.

## Удаление

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/XanModForOld/main/XanModForOld.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s") --uninstall'
```

## Файлы и службы

| Путь | Назначение |
|---|---|
| `/etc/apt/sources.list.d/xanmod-release.list` | Источник пакетов XanMod |
| `/usr/share/keyrings/xanmod-archive-keyring.gpg` | Ключ репозитория |
| `/etc/apt/preferences.d/90-xanmodforold` | Приоритеты пакетов APT |
| `/var/lib/xanmodforold/packages.list` | Реестр пакетов установщика |
| `/var/backups/xanmodforold/` | Временные резервные копии для отката при ошибках |

## Диагностика

```bash
# Текущее ядро
uname -r

# Установленные пакеты XanMod
dpkg -l 'linux-*xanmod*'

# Файлы загрузки
ls -l /boot
```
