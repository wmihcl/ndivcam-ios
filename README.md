# NDIVCam — виртуальная камера с NDI-потоком (iOS tweak)

Твик на Theos, который подменяет картинку камеры на **живой NDI-поток** из сети.
Всё управление — **раздел «NDIVCam» в стандартном приложении Настройки** (как у Crane),
никаких плавающих кнопок на экране.

За основу взяты:

* [EthanArbuckle/vcam-ios](https://github.com/EthanArbuckle/vcam-ios) — точка перехвата кадров
  (`BWNodeOutput -emitSampleBuffer:`);
* [lxxsoufahk/VCam](https://github.com/lxxsoufahk/VCam) — работа с `AVFoundation`/`CMSampleBuffer`;
* официальный **NDI SDK v6 (Apple)** — `Install_NDI_SDK_v6_Apple.pkg` → `lib/iOS/libndi_ios.a`
  (arm64) + заголовки `include/Processing.NDI.*`.

> Из трёх архивов для iOS подходит только `Install_NDI_SDK_v6_Apple.pkg`.
> Android-архив — Java/JNI-биндинги, Linux — `libndi.so`, в твик они не годятся.

---

## Архитектура (три компонента)

```
 ┌──────── Настройки → NDIVCam (arm64e) ────────┐
 │  тумблер Virtual Camera, Mirror               │
 │  Search Network → выбор NDI-потока            │
 │  статус + превью потока                       │
 │  пишет: com.ndivcam.tweak.plist               │
 └───────────────┬───────────────────────────────┘
                 │  prefs + запрос поиска (searchSeq)
 ┌───────────────▼──── ndivcamrecv (arm64, LaunchDaemon) ─────┐
 │  NDI SDK: find (поиск) + receiver (поток)                   │
 │  пишет кадры BGRA в POSIX shared memory (3 слота)           │
 └───────────────┬─────────────────────────────────────────────┘
                 │  /ndivcam_bridge_v1 (shm, фолбэк — файл)
 ┌───────────────▼──── mediaserverd / applecamerad / app (arm64e) ─┐
 │  hook BWNodeOutput -emitSampleBuffer:                           │
 │  hook captureOutput:didOutputSampleBuffer:fromConnection:       │
 │  CIImage из слота → aspect-fill → render в CVPixelBuffer         │
 └──────────────────────────────────────────────────────────────────┘
```

**Почему NDI вынесен в отдельный демон.** `libndi_ios.a` содержит только слайсы
`arm64` и `x86_64`. SpringBoard, mediaserverd, applecamerad и приложения на A12+ —
процессы **arm64e**, и `dlopen` arm64-образа в них падает с
`mach-o file, but is an incompatible architecture (have 'arm64', need 'arm64e')`
(вплоть до SIGKILL CODESIGNING). Поэтому:

* твик — fat `arm64 + arm64e`, без единого символа NDI;
* весь NDI живёт в демоне `ndivcamrecv` (arm64), связь — только через разделяемую память
  и plist-настройки.

**Глобальность.** Тумблер «Virtual Camera» пишет `enabled` в
`/var/mobile/Library/Preferences/com.ndivcam.tweak.plist`. Это единственный источник истины:

* демон по нему стартует/останавливает приём NDI;
* хук в процессе камеры по нему решает, подменять ли кадр (`header->enabled` в мосте).

Включённый тумблер = подмена во **всех** приложениях и системной камере, независимо от
того, что за клиент.

### Хуки

| Точка | Зачем |
|---|---|
| `BWNodeOutput -emitSampleBuffer:` | CapturePipeline (mediaserverd на старых iOS, applecamerad с iOS 16) |
| `captureOutput:didOutputSampleBuffer:fromConnection:` | клиенты, работающие напрямую с `AVCaptureVideoDataOutput` (пикеры, сторонние приложения) |

Второй хук ставится через runtime по всем классам, реализующим селектор
(в приложении Camera их 13, в mediaserverd 7), потому что метод объявлен протоколом.

---

## Раздел в Настройках

Настройки → **NDIVCam**:

* **Virtual Camera** — глобальный тумблер подмены;
* **Mirror Stream** — зеркалирование потока;
* **Search Network** — демон сканирует сеть, найденные потоки показываются списком,
  выбор применяется сразу и включает камеру;
* **Selected Stream** — текущий источник (или подсказка «No stream selected»);
* **Stream status** — состояние приёмника, мост, разрешение, fps, число кадров + живое превью.

Настройки лежат в `com.ndivcam.tweak.plist` и переживают респринг/перезагрузку.

---

## Сборка

```bash
# один раз
git clone --recursive https://github.com/theos/theos.git ~/theos
curl -L https://github.com/theos/sdks/releases/download/master-146e41f/iPhoneOS16.5.sdk.tar.xz \
  | tar -xJ -C ~/theos/sdks

cd ndi-vcam
export THEOS=~/theos PATH=~/theos/bin:$PATH
make                 # dylib (arm64+arm64e) + daemon (arm64) + prefs bundle (arm64+arm64e)
./package-local.sh   # .deb без dpkg-deb
```

Пакет: `packages/com.ndivcam.tweak_<version>_iphoneos-arm64.deb` (rootless, `/var/jb/...`).

Требования сборки: SDK ≤ 16.5 (`libndi_ios.a` собран под iOS 16.0+, с SDK 17+ `libc++`
не поддерживает такой deployment target); `ARCHS = arm64 arm64e` для твика и бандла,
`arm64` для демона.

CI: `.github/workflows/build.yml` (Theos + SDK 16.5 → `.deb` и dylib как артефакты).

---

## Установка

```bash
scp packages/com.ndivcam.tweak_*.deb root@<device>:/tmp/
ssh root@<device> "/var/jb/usr/bin/dpkg -i /tmp/com.ndivcam.tweak_*.deb"
```

`postinst` делает `uicache` для бандла, грузит `com.ndivcam.recv` и перезапускает
`mediaserverd`/`Prefs`. Фильтр инжекта — `mediaserverd`, `applecamerad` и основные
приложения с камерой.

---

## Использование

1. Настройки → NDIVCam.
2. **Search Network** → выбрать поток из списка.
3. Включить **Virtual Camera** (включается автоматически после выбора).
4. Открыть камеру/любое приложение с камерой — там будет поток.
5. Выключить тумблер — вернётся обычная камера.

Если поток не находится (multicast/mDNS режется) — впишите IP отправителя в
**Sender IP (manual)** в настройках: он уходит в `p_extra_ips`, и NDI подключается к хосту
напрямую, без mDNS-обнаружения. Это единственный способ поднять поток в режиме
Personal Hotspot.

---

## Требования к подписи и sandbox

Демон **обязательно** подписывается с `daemon/entitlements.plist`:

```bash
ldid -Sdaemon/entitlements.plist var/jb/usr/libexec/ndivcamrecv
```

`package-local.sh` делает это автоматически. Без `platform-application` launchd убивает
бинарник с `exit 137`, а без `com.apple.private.security.no-sandbox` демон бежит в
default-deny профиле и получает `EPERM (errno 1)` на `/private/var/tmp`. Симптом в логе:

```
bridge open failed (index 0, create 1): errno 1
```

---

## Диагностика

Всё пишется в `/private/var/tmp/ndivcam/ndivcam.log` (каталог 0777, доступен всем процессам;
stderr демона дублируется в `/private/var/tmp/ndivcam/daemon.err`):

```bash
ssh root@device 'tail -f /private/var/tmp/ndivcam/ndivcam.log'
```

> На Dopamine/roothide `/var/tmp` внутри джейлбрейк-процессов может быть примонтирован
> как `/rootfs/private/var/tmp`. Если файла нет по основному пути — ищите там:
> `find /rootfs/private/var/tmp -name '*' -path '*ndivcam*'`.

Ожидаемая картина:

```
[mediaserverd]   camera hooks installed in mediaserverd
[ndivcamrecv]    state dir /private/var/tmp/ndivcam
[ndivcamrecv]    frame bridge ready (file:/private/var/tmp/ndivcam/.ndivcam_bridge)
[ndivcamrecv]    NDI initialize=1 version=NDI SDK APPLE … 6.4.0.2 supported_cpu=1
[ndivcamrecv]    prefs resolved via AppGroup: …/.jbroot-…/com.ndivcam.tweak.plist
[ndivcamrecv]    find: 1 source(s) reported after 250ms
[ndivcamrecv]      • MACHINE (Stream)
[ndivcamrecv]    state: receiving
[Camera]         first frame substituted: source … -> target …
```

Ключевые строки для проверки:

| Строка | Значит |
|---|---|
| `frame bridge ready` | sandbox/entitlements в порядке; при `errno 1` демон запущен без `no-sandbox` |
| `prefs resolved via AppGroup` | демон видит тот же plist, что и Настройки |
| `find: N source(s)` | поиск отработал; `0 source(s)` — mDNS не доходит (см. ниже) |
| `state: receiving` | поток подключён и кадры идут |

Демон раз в секунду кладёт JPEG последнего кадра в
`/private/var/tmp/ndivcam/ndivcam_preview.jpg` — быстрый способ проверить, что поток декодируется.
Превью также видно в Настройки → NDIVCam → Stream status.

### Если поток не находится

1. **Personal Hotspot и изоляция клиентов.** iPhone в режиме точки доступа (и большинство
   роутеров с client isolation) **режут mDNS/multicast**, которыми NDI анонсирует источники.
   Впишите IP отправителя в **Sender IP (manual)** — демон передаст его в
   `p_extra_ips` у `NDIlib_find_create_v2`, и NDI опросит хост напрямую, без обнаружения.
   Можно указать несколько адресов через запятую: `192.168.1.42,192.168.1.43`.
2. **Разные подсети / VPN.** То же решение — ручной IP.
3. **Источник только стартовал.** Finder'у нужно несколько секунд, чтобы увидеть отправителя;
   демон ждёт до 5 с за попытку.
4. **Отладка.** `find: 0 source(s) reported after 5000ms` при заданном IP — проверьте,
   что порт 5960/TCP+UDP и 5353/UDP достигают Mac.

---

## Ограничения

* **iOS 16.0+** — `libndi_ios.a` собран с минимальной версией iOS 16.0;
* только видео; NDI-аудио не подменяется;
* максимум 1920×1080 на кадр; 4K-источники ресемплируются вниз через vImage;
* неподдерживаемый формат пикселей камеры пропускается (в лог пишется формат);
* до первого кадра от источника выводится нейтральный «no signal» кадр;
* CoreImage недоступен в демоне (нет EAGL-контекста) — превью рисуется через
  `CGBitmapContext`;
* если `shm_open` недоступен, используется файловый маппинг — транспорт виден в статусе.
