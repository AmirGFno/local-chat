# L Chat (Flutter + WebSocket + E2EE)

یک اپ چت برای ویندوز و اندروید که به سرور WebSocket در شبکهٔ محلی (LAN) وصل می‌شود.
روم بسازید، وارد روم‌های فعال شوید و زنده گفتگو کنید. پیام‌ها **سرتاسری رمزنگاری** می‌شوند:
سرور هرگز متن پیام را نمی‌بیند.

> **هیچ داده‌ای ذخیره نمی‌شود.** روم‌ها و پیام‌های رمزشده فقط در RAM سرور هستند و با ری‌استارت پاک می‌شوند.
> کلید روم فقط در RAM اپ است و با خروج از روم یا حذف روم پاک می‌شود.
> روی دستگاه فقط **آدرس سرور، نام نمایشی، تم، زبان** و **کلید خصوصی دستگاه** (در حافظهٔ امن) ذخیره می‌شوند.

## ساختار پروژه

```
server/                      سرور Node.js (ws) + تست‌ها
  index.js
  test/chat.test.js
app/                         اپ Flutter (ویندوز و اندروید)
  lib/
    main.dart                نقطهٔ ورود و تعیین صفحهٔ اول
    app/app_controller.dart  وضعیت برنامه، اتصال، تم و زبان
    services/
      ws_service.dart        اتصال WebSocket
      crypto_service.dart    X25519 + HKDF + AES-256-GCM
      room_controller.dart   وضعیت روم، تبادل کلید و پیام‌های رمزشده
      local_host.dart        اجرای خودکار سرور در ویندوز
      settings_store.dart    ذخیرهٔ تنظیمات غیرحساس
    screens/                 تنظیمات، اتصال، روم‌ها، چت
    i18n/strings.dart        متن‌های فارسی و انگلیسی
    theme/palette.dart       تم هکری و تم تمیز
  assets/fonts/              JetBrains Mono (SIL OFL، آفلاین)
  scripts/generate_platforms.sh   ساخت پوشه‌های android/ و windows/
.github/workflows/build.yml  تست سرور، APK اندروید، بستهٔ ویندوز
```

---

## ۱. اجرای سرور

نیاز به Node.js نسخهٔ ۱۸ یا بالاتر دارد.

```bash
cd server
npm install
npm start          # پیش‌فرض: پورت 8080 روی 0.0.0.0
PORT=9000 npm start   # تغییر پورت
npm test           # تست‌های پروتکل
```

## ۲. نسخهٔ ویندوز: سرور داخلی

بستهٔ ویندوز (artifact با نام `windows-release`) شامل این‌هاست:

```
Release/
  local_chat.exe          اپ
  server/
    index.js              سرور
    package.json
    web/guest.html        صفحهٔ مهمان مرورگر (تولیدشده)
    node_modules/         وابستگی‌ها (ws)
    node.exe              Node.js پرتابل؛ نیاز به نصب Node.js نیست
  ...                     DLL و فایل‌های Flutter
```

**پوشهٔ `server/web/` بخشی از بسته است.** استپ «Bundle chat server» در CI پیش از کپی، `node ../server/scripts/build-guest-page.js` را اجرا می‌کند و بعد `server/web/` را کامل (همراه `node_modules/`) داخل `Release/server` می‌گذارد؛ دو بررسی `test -s .../web/guest.html` و `test -f .../node_modules/ws/package.json` هم جلوی بستهٔ ناقص را می‌گیرند. اگر صفحهٔ مهمان در یک بسته نباشد، سرور **کرش نمی‌کند**: یک هشدار در لاگ می‌نویسد، به مرورگر صفحهٔ ۵۰۳ با توضیح «`node scripts/build-guest-page.js` را اجرا کنید» می‌دهد، و WebSocket و اپ کامل کار می‌کنند (همین رفتار در سرور Dart اندروید هم هست).

منطق اجرا:

1. اپ بررسی می‌کند پورت `8080` روی `127.0.0.1` باز است یا نه. اگر باز باشد، سرور از قبل در حال اجراست.
2. اگر باز نباشد و آدرس هاست به همین دستگاه اشاره کند، `server/node.exe index.js` را در پوشهٔ `server` اجرا می‌کند؛ بدون پنجرهٔ CMD.
3. تا ۱۰ ثانیه منتظر باز شدن پورت می‌ماند و بعد وصل می‌شود.
4. اگر `node.exe` همراه نباشد، `node.exe` را در `PATH` با مسیر کامل پیدا می‌کند (و اگر پیدا نشد، با `lpApplicationName = null` جست‌وجو را به خود ویندوز می‌سپارد)، پس پیام «نصب است؟» بی‌دلیل نمی‌آید.
5. ساخت پروسه با `CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT` است؛ بلوک محیط UTF-16 است، پس `PORT`/`HOST` درست به فرزند می‌رسند.
6. اگر استارت شکست بخورد، **۱۰ خط آخر `server-stderr.log`** در همان پیام خطا نشان داده می‌شود؛ اگر لاگ خالی بود، مسیر لاگ و کد خطای Win32 می‌آید و در تنظیمات دکمهٔ **مشاهده لاگ سرور** (با کپی) هم هست.

آدرس‌ها:

| کاربرد | آدرس |
|--------|------|
| خود همین دستگاه | `ws://127.0.0.1:8080` |
| سایر دستگاه‌های شبکه | `ws://<LAN-IP>:8080` (در صفحهٔ اتصال نمایش داده می‌شود و قابل کپی است) |

سرور بعد از بستن اپ هم تا ری‌استارت یا بستن `node.exe` از Task Manager در حال اجرا می‌ماند.

## ۳. پیدا کردن IP و فایروال ویندوز

- IP: در PowerShell دستور `ipconfig` را بزنید و **IPv4 Address** کارت شبکهٔ فعال (Wi-Fi یا Ethernet) را ببینید، مثلاً `192.168.1.50`. اپ همین آدرس را هم در صفحهٔ اتصال نشان می‌دهد.
- فایروال: Windows Defender Firewall → **Advanced settings** → **Inbound Rules** → **New Rule…** → **Port** → TCP → `8080` → **Allow the connection**.
- شبکه را **Private** انتخاب کنید؛ در شبکهٔ Public دستگاه‌های دیگر معمولاً دیده نمی‌شوند.
- اگر دستگاه‌ها هنوز وصل نمی‌شوند، هر دو دستگاه باید در یک Wi-Fi/LAN باشند و «AP isolation» روی روتر خاموش باشد.

## ۴. اندروید

اندروید می‌تواند هم میزبان باشد و هم به میزبان وصل شود. میزبانی با سرور داخلی (Dart) روی پورت `8080` و `0.0.0.0` انجام می‌شود، و سرویس پیش‌زمینه آن را زنده نگه می‌دارد.

- **Wi-Fi:** آدرس Wi-Fi دستگاه نمایش داده می‌شود.
- **فقط هات‌اسپات:** اگر Wi-Fi نباشد، آدرس هات‌اسپات (مثل `192.168.43.1`) نمایش داده می‌شود. آدرس هر ۵ ثانیه بازخوانی می‌شود، پس تغییر شبکه بدون باز کردن دوبارهٔ برنامه دیده می‌شود.
- دستگاه‌های دیگر آدرس `ws://<IP>:8080` را وارد می‌کنند.
- `AndroidManifest.xml` مجوز `INTERNET` و `usesCleartextTraffic="true"` را دارد تا `ws://` به IP محلی مجاز باشد.

## ۴٫۱ مهمان وب (بدون برنامه)

میزبان (ویندوز یا اندروید) همان پورت `8080` را برای صفحهٔ مرورگر هم باز می‌کند. دستگاهی که برنامه ندارد، آدرس `http://<IP>:8080` را در مرورگر باز می‌کند، نام می‌گذارد، و می‌تواند اتاق بسازد، فهرست اتاق‌ها را ببیند، وارد شود و گفتگو کند. رمزنگاری همان است که برنامه استفاده می‌کند (X25519، HKDF-SHA256، AES-256-GCM)، پس پیام‌ها برای کاربران برنامه خوانا هستند.

- **دامنهٔ دسترسی مهمان فقط چت و ارسال فایل است**: ساخت اتاق، تغییر نام/تنظیمات، اخراج عضو، حذف پیام برای همه، رمز اتاق و بازی/لابی برای مهمان وجود ندارد و سرور هم این فرمان‌ها را از هر اتصال مرورگری رد می‌کند. صفحهٔ مهمان دکمه و فرم ساخت اتاق ندارد.
- صفحهٔ مهمان تم **سادهٔ روشن** و **دارک معمولی** (بر اساس `prefers-color-scheme`) دارد و اثری از تم‌های ویژهٔ برنامه و افکت‌ها در آن نیست.
- فایل: مهمان فایل تا ۸ مگابایت را با کلید روم رمزنگاری و به‌صورت یک پیام می‌فرستد (همان قالبی که برنامه می‌خواند) و فایل‌های درون‌پیامی را می‌تواند از همان صفحه دانلود کند.
- کنار نام هر فرستنده دو نشان مختلف هست: 👑 **مالک** و 🌐 **مهمان**. برنامه هم همین دو آیکن را در حباب پیام و فهرست اعضا نشان می‌دهد (`senderOwner` / `senderGuest` / `isGuest`).
- روم رمزدار: مهمان وب پیش از ورود یک دیالوگ رمز می‌بیند (`prompt`) و تا تأیید رمز هیچ درخواستی فرستاده نمی‌شود؛ رمز فقط تا پایان همان صفحه نگه داشته می‌شود.
- روم بدون رمزنگاری سرتاسری در صفحهٔ مهمان با نشان «بدون رمزنگاری» و ارسال متن ساده پشتیبانی می‌شود.
- مهمان وب **نمی‌تواند** مدیریت کند: حذف اتاق، تغییر نام یا تنظیمات، حذف عضو، حذف پیام برای همه، و تعیین/برداشتن رمز روم. سرور این فرمان‌ها را از هر اتصال مرورگری رد می‌کند (اتصال مرورگر هدر `Origin` دارد و برنامه ندارد). این یک محافظ برای مرورگر است، نه احراز هویت.
- صفحه کاملاً آفلاین است (بدون CDN)، چون دستگاه‌های هات‌اسپات اینترنت ندارند.
- صفحه با `node scripts/build-guest-page.js` (در پوشهٔ `server/`) ساخته می‌شود و هم در `server/web/guest.html` و هم در `app/lib/server/guest_page.dart` ذخیره می‌شود. تست‌ها اگر نسخه‌ها ناهمگون باشند شکست می‌خورند.
- `server/web/vendor.js` بسته‌ای از `@noble/curves`، `@noble/hashes` و `@noble/ciphers` (نسخه‌های 2.5.x) است که یک‌بار ساخته و در ریپو نگه داشته می‌شود.

## ۵. ساخت اپ (توسعه‌دهنده)



پیش‌نیاز: Flutter stable. برای اندروید JDK 17 و Android SDK، برای ویندوز Visual Studio 2022 با «Desktop development with C++».

```bash
cd app
flutter pub get
bash scripts/generate_platforms.sh          # android/ و windows/ را از قالب رسمی می‌سازد
flutter analyze
flutter run -d windows                       # یا -d <device> برای اندروید
flutter build apk --release
flutter build windows --release
```

> `flutter build apk --release` محلی بدون متغیرهای امضا، با کلید debug امضا می‌شود. APK‌ای که CI می‌سازد با keystore ثابت امضا می‌شود؛ بخش بعد را ببینید.

### امضای اندروید و آپدیت APK

اندروید فقط وقتی یک APK را روی نسخهٔ قبلی نصب می‌کند که **applicationId یکسان** و **همان کلید امضا** داشته باشد، و `versionCode` بزرگ‌تر. CI هر دو را تضمین می‌کند:

- **کلید ثابت:** CI با keystore‌ای امضا می‌کند که در GitHub Secrets است و داخل repository نیست.
- **versionCode:** برابر شماره run در GitHub Actions است (`--build-number=${{ github.run_number }}`)، پس هر بیلد از قبلی بالاتر است.
- **applicationId:** ثابت است و در `scripts/generate_platforms.sh` تنظیم می‌شود.

Secrets لازم (Settings → Secrets and variables → Actions → New repository secret):

| Secret | مقدار |
|--------|-------|
| `ANDROID_KEYSTORE_BASE64` | فایل keystore به صورت base64 |
| `ANDROID_KEYSTORE_PASSWORD` | رمز keystore |
| `ANDROID_KEY_ALIAS` | نام کلید داخل keystore |
| `ANDROID_KEY_PASSWORD` | رمز کلید |

ساخت keystore (یک بار، روی سیستم خودتان، با JDK):

```bash
keytool -genkeypair -v -keystore release.p12 -storetype PKCS12 \
  -alias localchat -keyalg RSA -keysize 2048 -validity 10000
base64 -w0 release.p12 > release.p12.b64     # مقدار ANDROID_KEYSTORE_BASE64
```

در ویندوز (PowerShell): `[Convert]::ToBase64String([IO.File]::ReadAllBytes("release.p12"))`.

- **نسخهٔ پشتیبان بگیرید.** اگر keystore یا رمزها گم شوند، دیگر نمی‌توان آپدیت داد و کاربران باید حذف و نصب کنند. فایل keystore را هرگز commit نکنید.
- اگر Secrets تنظیم نشده باشند، job اندروید با پیام «Release signing secrets missing» متوقف می‌شود؛ عمداً به کلید debug برنمی‌گردد.
- **نکتهٔ انتقال:** APKهای قبلی با کلید دیگری امضا شده‌اند. روی اولین نسخه‌ای که با keystore جدید ساخته می‌شود **یک بار** باید اپ قبلی حذف و نصب شود. از آن به بعد آپدیت بدون حذف کار می‌کند.
- job اندروید در summary، گواهی امضا و `package` (شامل `versionCode`) را چاپ می‌کند تا بتوانید بررسی کنید.

## ۶. اجرای اول و تنظیمات

**اجرای اول:** فرم راه‌اندازی باز می‌شود. آدرس هاست (پیش‌فرض ویندوز `ws://127.0.0.1:8080`، اندروید `ws://192.168.1.104:8080`)، نام نمایشی، تم و زبان را انتخاب کنید و **اتصال و ذخیره** را بزنید. آدرس و نام فقط بعد از اتصال موفق ذخیره می‌شوند.

**اجراهای بعدی:** اپ بدون پرسیدن دوباره، با تنظیمات ذخیره‌شده وصل می‌شود. اگر اتصال نشد، پیام خطا همراه دکمه‌های **تلاش مجدد** و **ویرایش تنظیمات** نمایش داده می‌شود.

**صفحهٔ تنظیمات** (از صفحهٔ روم‌ها با آیکون چرخ‌دنده): آدرس هاست، نام نمایشی، تم و زبان. تغییر تم و زبان فوری اعمال و ذخیره می‌شود. تغییر آدرس یا نام، اتصال مجدد می‌سازد.

### ۶٫۱ بررسی و اصلاح خودکار آدرس اتصال

- **پورت:** پورت باید بین ۱ تا ۶۵۵۳۵ باشد؛ پورت سرور **۸۰۸۰** است. پورت خارج از این بازه یا آدرس ناخوانا پیش از اتصال رد می‌شود و آدرس پیشنهادی همان پلتفرم (`ws://127.0.0.1:8080` در ویندوز، `ws://<IP فعلی>:8080` در اندروید) با یک دکمه پیشنهاد می‌شود. پورتی غیر از ۸۰۸۰ فقط **هشدار** می‌دهد (چون هاست خود دستگاه می‌تواند روی ۸۰۸۱–۸۰۸۴ هم اجرا شود) با دکمهٔ «استفاده از پورت ۸۰۸۰».
- **طرح آدرس:** اگر `ws://` نوشته نشده باشد (یا `http(s)://` باشد) خودکار به `ws://`/`wss://` تبدیل می‌شود و یک راهنمای کوتاه نشان داده می‌شود.
- **IP قدیمی:** اگر آدرس ذخیره‌شده یک IP محلی است که با IP فعلی این دستگاه یکی نیست، کنار فیلد هشدار «IP فعلی این دستگاه … است» با دکمهٔ **استفاده از IP فعلی** می‌آید (پورت انتخابی حفظ می‌شود).
- **پیام خطای اتصال:** علاوه بر جزئیات، همیشه این راهنما هم می‌آید: پورت درست ۸۰۸۰ است، سرور روی دستگاه میزبان روشن باشد، و اگر باز هم وصل نشد آدرس را بازنشانی کنید. در صفحهٔ خطا دکمهٔ **بازنشانی آدرس و تلاش مجدد** هست.
- **دکمهٔ Reset** (آیکون چرخش کنار فیلد): آدرس را به **آدرس فعلی همین دستگاه** برمی‌گرداند و فوراً ذخیره می‌کند؛ یعنی همان `ws://<IP LAN فعلی>:<پورت>` که هنگام هاست‌شدن در صفحهٔ اتصال نمایش داده می‌شود (اگر هاست روشن باشد، دقیقاً همان آدرس با همان پورت). اگر هیچ IP محلی نباشد (آفلاین یا بدون Wi-Fi) به `ws://127.0.0.1:8080` برمی‌گردد و هرگز یک IP ثابت/قدیمی نمی‌گذارد. در اولین اجرا هم فیلد آدرس به‌جای مقدار نمونه، با IP فعلی دستگاه پر می‌شود.
- منطق این بررسی‌ها در `app/lib/services/host_address.dart` (بدون وابستگی به Flutter) است و `app/test/host_address_test.dart` آن را تست می‌کند: نرمال‌سازی، بازهٔ پورت، IP قدیمی، تبدیل `http(s)`، IPv6 و پیش‌فرض هر پلتفرم.

## ۷. تم‌ها و زبان

- **تم هکری:** پس‌زمینهٔ سیاه-سبز، لهجهٔ سبز نئونی با سایهٔ درخشان، فونت JetBrains Mono، شبکهٔ متحرک و خط‌های اسکن.
- **تم تمیز:** پس‌زمینهٔ روشن، آبی حرفه‌ای، کارت‌ها و سایه‌های ملایم.
- **تم شیشه‌ای (Glass، شبیه iOS):** شفق قطبی رنگی (آبی/بنفش/صورتی/نعنایی) با orbهای نورانی پشت همه‌چیز، و روی آن شیشهٔ مات واقعی با `BackdropFilter`، حاشیهٔ نازک روشن، highlight داخلی و سایهٔ نرم؛ گوشه‌های گرد بزرگ، هدر/حباب/کارت/منو/دیالوگ/فیلد ورودی همه با یک زبان. حباب پیام خودی آبی iOS با متن سفید و حباب دیگران شیشهٔ سفید است. منوها و دیالوگ‌ها با رنگ **مات** (blend پالت روی پس‌زمینه) کشیده می‌شوند، پس هیچ متنی از لایهٔ زیر دیده نمی‌شود.
- **تم تلگرام:** هدر آبی `#2AABEE`، حباب خودی سبز روشن کلاسیک تلگرام (`#EFFDDE`)، حباب دیگران سفید، گوشه‌های نامتقارن، تیک‌ها و فیلد ورودی تلگرامی. پس‌زمینه‌ها: **آسمان آبی، نعنایی، یاسی، غروب، شب آبی و خاکستری روشن** — هر کدام یک گرادیان نرم + الگوی **doodle کم‌رنگ تلگرام** (هواپیما، ستاره، قلب، ابر، برگ، حباب، نت) و نسخهٔ تیره. پیش‌فرض تلگرام = آسمان آبی.
- **زبان:** فارسی (RTL) و انگلیسی (LTR). انتخاب زبان با فرمت ساعت و جهت متن اعمال می‌شود.
- **برچسب پس‌زمینه‌ها:** همهٔ شناسه‌ها (`bg_aurora`, `bg_tg_sky`, …) نام فارسی/انگلیسی دارند و هرگز کلید خام در UI دیده نمی‌شود؛ اگر ترجمه‌ای نبود، نام خوانا از شناسه ساخته می‌شود. صفحهٔ تنظیمات هم به کارت‌های جداگانه (اتصال، آواتار، میزبانی، دستگاه، ظاهر، چت، اعلان‌ها، پیشرفته) با فاصلهٔ کافی تقسیم شده تا هیچ کنترلی روی برچسب دیگری نیفتد.

## ۷٫۱ اعلان‌ها، نشان‌های خوانده‌نشده و جستجو

- **نشان خوانده‌نشده:** برای هر روم تعداد پیام‌های تازه نشان داده می‌شود (تا `99+`)، با یک نقطهٔ رنگی اگر پیامی شما را منشن کرده باشد. «محل خواندن» هر روم در حافظهٔ امن ذخیره می‌شود و با باز کردن روم (یا رسیدن به آخرین پیام) پاک می‌شود.
- **اعلان:** در اندروید اعلان سیستمی (کانال `local_chat/notify`، لمس اعلان همان روم را باز می‌کند) و در ویندوز بنر داخل برنامه. متن اعلان به‌طور پیش‌فرض فقط «پیام جدید» یا «{نام} شما را منشن کرد» است؛ نمایش متن رمزگشایی‌شده در تنظیمات و به‌صورت پیش‌فرض خاموش است. رومی که همان لحظه باز است و برنامه در پیش‌زمینه، اعلان نمی‌دهد.
- **منشن:** `@نام` فقط برای اعضای همان روم برجسته می‌شود (مرز کلمه رعایت می‌شود، نام‌های فارسی هم پشتیبانی می‌شوند).
- **جستجو:** جستجوی سراسری روی نام روم‌ها، افراد و متن پیام‌ها، و جستجوی داخل یک روم از منوی روم یا با `Ctrl+F`. پیام‌ها فقط در حافظه و برای همان جستجو رمزگشایی می‌شوند؛ چیزی نوشته نمی‌شود.
- **تیک تحویل/خوانده‌شدن:** پیام‌های خودتان با یک تیک (رسیده) و دو تیک (خوانده‌شده) نشان داده می‌شوند و قابل خاموش کردن هستند.
- **صف آفلاین:** پیامی که هنگام قطع‌بودن هاست نوشته شود، رمزنگاری‌شده در حافظه می‌ماند و با اتصال بعدی ارسال می‌شود (روی دیسک نوشته نمی‌شود).

## ۷٫۲ لینک روم، پشتیبان و مدیریت دستگاه

- **لینک روم:** «کپی لینک روم» یک لینک `localchat://room?host=…&id=…&name=…` می‌سازد؛ باز کردن آن در اندروید همان روم را باز می‌کند.
- **پشتیبان رمزنگاری‌شده:** از تنظیمات می‌توانید از همهٔ روم‌ها، کلیدها و تاریخچه یک فایل `.lcbackup` بسازید. فایل با گذرواژه شما (PBKDF2-HMAC-SHA256 با ۲۱۰٬۰۰۰ دور و AES-256-GCM) قفل می‌شود؛ داخل فایل هم فقط پاکت‌های رمزشده هستند. بازگردانی، پیام‌های تکراری را نادیده می‌گیرد.
- **مدیریت دستگاه:** بخش «داده‌های این دستگاه» تعداد کلیدها و پیام‌های هر روم را نشان می‌دهد و می‌توانید نسخهٔ همان دستگاه را حذف کنید. شناسه‌های فنی (کد کاربری، اثر انگشت کلید) فقط در «حالت پیشرفته» دیده می‌شوند.
- **نمایشگر تصویر در برنامه:** تصاویر داخل برنامه با بزرگ‌نمایی و ورق‌زدن بین تصاویر همان روم باز می‌شوند.
- **کشیدن و رها کردن (ویندوز):** فایل‌هایی که روی پنجره رها کنید به همان روم فرستاده می‌شوند.
- **همگام‌سازی ساعت:** اختلاف ساعت با هاست از `serverTime` پیام خوش‌آمد گرفته و ذخیره می‌شود؛ نمایش و ترتیب پیام‌ها بر اساس زمان هاست (`receivedAt`) است.

## ۷٫۳ آواتارها

- **۵۰ آواتار آمادهٔ DiceBear** به‌صورت PNG ۲۵۶×۲۵۶ در `app/assets/avatars/av_01.png` … `av_50.png` **داخل بسته** هستند (بدون دانلود، بدون CDN، بدون وابستگی شبکه). شش استایل با seed ثابت هر شناسه ترکیب شده‌اند: `avataaars`، `lorelei`، `adventurer`، `bottts`، `thumbs` و `micah`. حجم کل ~۵۸۰ کیلوبایت است.
- اسکریپت تولید: `scripts/avatars/generate-avatars.js` (Node + `@dicebear/core` + `@dicebear/collection` + `@resvg/resvg-js`). فقط وقتی پک عوض شود اجرا می‌شود؛ خروجی در ریپو کامیت است. لایسنس استایل‌ها و attribution در `app/assets/avatars/LICENSE.md` و `THIRD_PARTY_NOTICES.md`.
- **منوی انتخاب آواتار:** یک دیالوگ با شبکهٔ ریسپانسیو (۳ تا ۸ ستون بر اساس عرض پنجره)، اسکرول‌پذیر، سلول‌های همیشه مربع و بدون بریدگی، سازگار با RTL/LTR، با رنگ‌های پالت همان تم (خوانا در روشن و تاریک). انتخاب با تیک دیده می‌شود و بلافاصله ذخیره می‌شود.
- انتخاب در حافظهٔ امن دستگاه (`identity_avatar`) می‌ماند (بعد از **ری‌استارت** هم)، با `avatarId` در `join` فرستاده می‌شود و به پیام‌های تازه و تاریخچه، فهرست اعضا، هدر صفحهٔ روم‌ها و حباب پیام‌های دیگران می‌رسد.
- «بدون آواتار» (خانهٔ اول شبکه) به دایرهٔ رنگ هویتی با حرف اول نام برمی‌گردد؛ `avatarId` نامعتبر، null یا فایل ناموجود هم همان دایره را می‌کشد (`errorBuilder`) و هیچ خطایی در UI نمی‌دهد.
- صفحهٔ مهمان مرورگر همین PNGها را از هاست می‌گیرد (`/avatars/av_XX.png`)؛ اگر هاستی آن‌ها را نداشته باشد، تصویر مخفی می‌شود و فقط نام فرستنده می‌ماند.
- **نام همیشه کنار آواتار است، هرگز به‌جای آن:** در حباب پیام‌ها، فهرست اعضا، هدر روم و صفحهٔ مهمان، تصویر کوچک درست کنار نام می‌آید و نام هیچ‌وقت پنهان یا جایگزین نمی‌شود؛ پیام‌های خودتان هم نام و نشان «شما» را دارند.
- **آواتار تزئین است، نه هویت:** هیچ‌جای برنامه از آواتار برای تشخیص فرستنده استفاده نمی‌شود (نه در پیام‌ها، نه در اعضا، نه در بازی‌ها)؛ هویت را فقط نام و کد دائمی دستگاه روشن می‌کند. دو نفر می‌توانند آواتار یکسان داشته باشند و این هیچ اثری بر تشخیص پیام‌هایشان ندارد.
- **هویت پس از بستن و باز کردن برنامه:** شناسهٔ اتصال (`clientId`) با هر اتصال تازه عوض می‌شود، پس تشخیص «پیام خودم» با کد دائمی دستگاه (`U-…` در حافظهٔ امن) انجام می‌شود (`app/lib/services/identity_match.dart`، تست در `app/test/identity_match_test.dart`). با این کار پیام‌های خودتان پس از ری‌استارت هم «مال شما» می‌مانند.
- عنوان ساختن سرور در همهٔ زبان‌ها «روی این دستگاه میزبانی کن» است (نه «گوشی»).

## ۷٫۴ شطرنج

- **موتور کامل قواعد** در `app/lib/games/chess/chess_engine.dart`: حرکت‌های قانونی، کیش، مات، پات، سه‌بار تکرار، قانون پنجاه حرکت، کمبود مهره، ارتقای سرباز، آن‌پاسان و قلعه؛ صحت با perft (`20/400/8902` از وضعیت شروع، `48/2039` کیوی‌پیته، `14/191/2812` و `6/264/9467` از دو وضعیت مرجع) آزموده شده و تست آن در `app/test/chess_engine_test.dart` است.
- **حریف کامپیوتر** در `app/lib/games/chess/chess_ai.dart`: چهار سطح (آسان/متوسط/سخت/استاد)، آلفا-بتا با جدول موقعیت مهره‌ها و جست‌وجوی آرام برای گرفتن‌ها؛ جست‌وجو پس از یک فریم آغاز می‌شود تا صفحه هنگام فکر کردن یخ نزند.
- **سه حالت در یک صفحه:** با کامپیوتر، دو نفر روی یک دستگاه، و آنلاین روی میزهای همان روم. حالت آنلاین از پروتکل هاست (`chess_move`، `chess_command`، `game_lobby_watch`) استفاده می‌کند؛ هر بازیکن روی دستگاه خودش بازی می‌کند و بقیه همان میز را «تماشا» می‌کنند.
- **همه‌چیز داخل صفحهٔ بازی:** لابی (ساختن میز، فهرست میزها، نشستن، ترک میز)، تماشای بازی دیگران، فهرست حرکت‌ها، ساعت‌ها، درخواست مساوی، تسلیم، پیشنهاد بازی دوباره با تعویض رنگ و انتخاب مهرهٔ ارتقا همه در همین صفحه‌اند؛ هیچ صفحه یا دیالوگ جدا برای لابی باز نمی‌شود.
- **بدون دکمهٔ بازگردانی در بازی دونفرهٔ یک دستگاه** (طبق خواسته)؛ بازگردانی فقط در بازی با کامپیوتر است و جفت حرکت را با هم برمی‌گرداند.
- **دو نسخهٔ جدا، یکی برای اندروید و یکی برای ویندوز:** نسخهٔ اندروید تختهٔ تمام‌عرض با نوار بازیکن بالا و پایین، منوها به‌صورت شیت از پایین صفحه و بازخورد لرزشی برای هر حرکت (لرزش محسوس‌تر برای گرفتن مهره و کیش) است؛ نسخهٔ ویندوز تخته در سمت چپ و نوار کنارِ همیشه‌پیدا با ساعت‌ها، حرکت‌ها، میزها و دکمه‌ها در سمت راست دارد، لبهٔ نوار با ماوس کشیده می‌شود، کلیک راست روی تخته منو را باز می‌کند و کلیدها فعال‌اند: `F` چرخش، `M` میز‌ها/حرکت‌ها، `H` راهنما، `N` بازی تازه، `R` تسلیم، `U` بازگردانی، `C` رونوشت، `Esc` بستن.
- **مهمان‌ها بازی نمی‌کنند:** همهٔ انواع پیام شطرنج و لابی در فهرست پیام‌های مسدودشدهٔ مهمان‌اند، هم در هاست Node و هم در هاست Dart.

## ۸. رمزنگاری سرتاسری (E2EE)

| بخش | روش |
|-----|------|
| کلید دستگاه | X25519. کلید خصوصی فقط در **حافظهٔ امن** (flutter_secure_storage) است و هرگز ارسال یا لاگ نمی‌شود. |
| کلید روم | ۳۲ بایت تصادفی AES-256-GCM که نفر اول روم می‌سازد. |
| انتقال کلید روم | عضو قدیمی‌تر کلید را با ECDH (X25519) + HKDF-SHA256 و AES-256-GCM برای عضو جدید wrap می‌کند. سرور پیام را فقط به `toId` می‌رساند. |
| پیام‌ها | AES-256-GCM با IV تصادفی ۱۲ بایتی. AAD شامل `roomId`، `senderId` و `timestamp` است. |
| سرور | فقط پاکت رمزشده (`iv`، `ciphertext`، `mac`) را نگه می‌دارد و پخش می‌کند. Plaintext پذیرفته نمی‌شود. |

جریان ورود عضو جدید:

1. عضو جدید `join_room` را همراه کلید عمومی خود می‌فرستد.
2. سرور لیست اعضا (با کلید عمومی) را به او می‌دهد و به بقیه `member_joined` می‌فرستد.
3. عضو قدیمی‌تر کلید روم را برای او wrap می‌کند و `wrapped_key` می‌فرستد.
4. عضو جدید کلید را باز می‌کند؛ پیام‌های قبلی رمزگشایی می‌شوند. تا آن زمان با «در انتظار کلید...» نشان داده می‌شوند.

**محدودیت‌ها (صادقانه):**

- کلیدهای عمومی از طریق سرور توزیع می‌شوند و **هنوز اعتبارسنجی خارج از باند** (مثل مقایسهٔ کد امنیتی بین دو دستگاه) ندارند. سرور مخرب می‌تواند کلید عمومی را عوض کند. برای شبکهٔ خانگی/دفتری قابل قبول است؛ برای امنیت بالاتر باید کد اثر انگشت اضافه شود.
- نام کاربر، زمان و اندازهٔ پیام به‌صورت متن ساده دیده می‌شوند؛ فقط محتوای پیام رمزنگاری می‌شود.
- اگر تنها عضو دارای کلید خارج شود، عضو بعدی کلید جدیدی نمی‌گیرد؛ در آن حالت باید از روم خارج و دوباره وارد شد.

### ۸٫۱ رمز روم (کنترل دسترسی، جدا از رمزنگاری)

رمز روم فقط تعیین می‌کند **چه کسی می‌تواند وارد شود**؛ هیچ چیزی را رمزنگاری نمی‌کند.

- حداقل ۴ و حداکثر ۶۴ نویسه. سرور فقط **هش + salt** را در حافظه نگه می‌دارد (Node: `scrypt`، هاست داخلی Dart: PBKDF2-HMAC-SHA256). رمز خام هرگز ذخیره، لاگ یا به هیچ کلاینتی فرستاده نمی‌شود؛ `room_created`/`room_joined`/`rooms` فقط `hasPassword: true/false` را می‌گویند.
- کدهای خطا: `ROOM_PASSWORD_REQUIRED`، `ROOM_PASSWORD_INVALID`، `PASSWORD_TOO_SHORT`، `PASSWORD_TOO_LONG`. کلاینت با دیدن این کدها دیالوگ رمز را نشان می‌دهد و اجازهٔ تلاش دوباره می‌دهد.
- تا وقتی رمز درست تأیید نشود، سرور نه اعضا، نه تاریخچه و نه کلید روم را برمی‌گرداند.
- `set_room_password` / `clear_room_password` فقط با `ownerToken` مالک. تغییر رمز فقط برای ورودهای بعدی است و **اعضای حاضر را بیرون نمی‌کند**؛ رویداد `room_password_changed` به همه می‌رسد.
- پس از خروج از روم، برای ورود دوباره رمز دوباره پرسیده می‌شود (رمز فقط تا پایان همان نشست در حافظهٔ RAM است).
- آیکن کلید (رمز روم) از آیکن قفل (رمزنگاری) جدا و متفاوت است: در لیست روم‌ها، هدر چت و دیالوگ اطلاعات روم.
- مهمان وب (`guest.html`) هم قبل از ورود دیالوگ/فرم رمز را می‌بیند؛ لینک `localchat://` هم پس از باز شدن روم، در صورت نیاز دیالوگ رمز را نشان می‌دهد.

### ۸٫۲ خاموش/روشن کردن رمزنگاری سرتاسری برای یک روم

- پیش‌فرض هر روم (و روم‌های قدیمی) `encryptionEnabled: true` است؛ مهاجرت لازم نیست.
- فقط مالک می‌تواند تغییرش دهد و اپ قبل از خاموش کردن، هشدار صریح نشان می‌دهد: پیام‌های جدید رمزنگاری نمی‌شوند، سرور می‌تواند آن‌ها را بخواند و روی دستگاه بدون رمز ذخیره می‌شوند.
- هر پیام پرچم خودش را دارد (`encrypted: true` همراه پاکت، یا `encrypted: false` همراه `text`). بنابراین پیام‌های رمزنگاری‌شدهٔ قبلی همان روم با کلید رومِ موجود همچنان رمزگشایی می‌شوند و کلید روم پاک نمی‌شود.
- در روم بدون رمزنگاری فقط متن ساده فرستاده می‌شود (فایل/پاسخ/فوروارد نیاز به پاکت دارند و غیرفعالند) و در بالای چت یک نوار قرمز «بدون رمزنگاری سرتاسری» دیده می‌شود. تاریخچهٔ آن روم روی دستگاه هم بدون رمز ذخیره می‌شود — این تنها استثنای قانون «هیچ متن ساده‌ای روی دیسک» است و در UI هم صریح گفته می‌شود.
- سرور با هر روم مطابق تنظیم خودش رفتار می‌کند: روم رمزنگاری‌شده پیام متنی را رد می‌کند و روم بدون رمزنگاری پاکت را.

## ۸٫۳ منوی بازی‌ها و زیرساخت لابی (بدون بازی واقعی)

هنوز هیچ بازی‌ای در این نسخه نیست؛ آنچه هست، جای خالیِ آماده و پروتکل کامل لابی است.

- **آیکن دستهٔ بازی (🎮)** در هدر چت، کنار آیکن پین: شیت بازی‌ها را باز می‌کند.
- **گرید بازی‌ها**: روی موبایل شیت پایین با ۲ ستون (لوگو + نام)، روی دسکتاپ تا ۸ ستون که با باریک شدن پنجره خودکار کم می‌شود (ترتیب سطری، سلول‌های شیشه‌ای هم‌خوان با تم). چون فهرست بازی‌ها (`kBundledGames`) خالی است، حالت خالی با توضیح نشان داده می‌شود؛ اولین بازی فقط باید یک `GameInfo` به همان فهرست اضافه کند.
- **لابی‌های فعال** در همان شیت: نام بازی، وضعیت، تعداد بازیکن/صف/تماشاگر و دکمه‌های پیوستن، رفتن به صف، ترک، شروع (admin) و حذف (admin). خالی‌بودنش هم حالت خالی خودش را دارد.
- **پروتکل لابی** (Node و هاست Dart، هر دو): `game_lobby_create/list/join/queue/leave/start/delete/state` با `lobbyId`, `gameId`, `adminId`, `minPlayers`, `maxPlayers`, `players[]`, `queue[]`, `spectators[]`, `status` (`waiting` / `full` / `playing` / `finished` / `cancelled`).
- **قواعدی که سرور اجرا می‌کند**: ظرفیت (۱ تا ۳۲، `min ≤ max`)، پر شدن صندلی‌ها و رفتن بقیه به صف، ارتقای سر صف به بازیکن وقتی صندلی آزاد می‌شود، تبدیل صف به تماشاگر هنگام شروع بازی، ورود به بازیِ در جریان فقط به‌صورت تماشاگر، رد شدن شروع/حذف از طرف کسی که admin نیست یا بازیکن نیست، بسته شدن لابی وقتی کسی برای بازی نمی‌ماند، و پاک شدن لابی‌های یک روم با حذف روم یا خروج/قطع شدن عضو.
- **مهمان وب**: در نمای روم یک بخش بازی با همان حالت خالی و فهرست لابی‌های فعال (فقط‌خواندنی) دارد.
- **مدل‌های Dart**: `GameLobby`، `GameLobbyStatus`، `GameLobbySeat`، `GameInfo`/`kBundledGames` و `GameLobbyController` (هم‌گام با هاست؛ هیچ منطق بازی در آن نیست).

## ۸٫۴ پخش صدا و ویدیو داخل برنامه

- فایل‌های صوتی/ویدیویی پیام‌ها با آیکن پخش داخل خود برنامه باز می‌شوند (پکیج `media_kit` روی اندروید و ویندوز؛ بدون وابستگی به پخش‌کنندهٔ بیرونی).
- کنترل‌ها: پخش/توقف، جابه‌جایی (seek)، بی‌صدا، تمام‌صفحه و بستن.
- تنها یک پخش هم‌زمان: هر پخش در صفحهٔ خودش است و با بسته شدن، پخش قطع و آزاد می‌شود؛ باز کردن فایل بعدی صفحهٔ قبلی را می‌بندد.
- فایل رمزگشایی‌شده فقط در **کش موقت** نوشته می‌شود و بعد از بستن پخش‌کننده همان فایل موقت پاک می‌شود. متن ساده هیچ‌وقت جایی ذخیره نمی‌ماند.

## ۸٫۵ صف آفلاین پایدار (پیام‌های در انتظار)

- پیامی که وقتی هاست در دسترس نیست نوشته می‌شود، هم در حافظه و هم روی دیسک نگه داشته می‌شود: فایل هر روم در `<پوشهٔ پشتیبانی برنامه>/outbox/<roomId>.bin`و محتوای آن **AES-256-GCM با کلید دستگاه** است که در **حافظهٔ امن** (flutter_secure_storage) ذخیره شده. حتی برای رومی که رمزنگاری سرتاسری‌اش خاموش است، صف روی دیسک بدون رمز نوشته نمی‌شود.
- با هر اتصال دوباره، صف خودکار پردازش می‌شود و هر پیام **با `senderId` نشست جدید دوباره رمزنگاری** می‌شود (شناسهٔ نشست بخشی از AAD است، پس پاکت نشست قبلی دیگر باز نمی‌شود).
- رابط کاربری: شمارندهٔ «در انتظار اتصال» در نوار نوشتن، با یک لیست بازشو: تلاش دوباره برای همه، یا حذف تک‌تک پیام‌ها. با حذف/خروج اتاق، صف رمزنگاری‌شدهٔ آن هم پاک می‌شود.
- فایل‌های در حال ارسال در صف ذخیره نمی‌شوند (حجم زیاد و وابسته به انتقال زنده)؛ صف مخصوص پیام‌های متنی است.
- تست: `app/test/outbox_store_test.dart` (رمزشده بودن روی دیسک، کلید اشتباه، فایل خراب، شناسهٔ ناامن).

## ۹. CI (GitHub Actions)

با push روی `main`:

| Job | کار | Artifact |
|-----|-----|----------|
| `server-test` | `npm ci` و `npm test` برای سرور | — |
| `dart-test` | `flutter analyze` (خروجی کامل در summary و artifact) و تست سرور Dart | `dart-analyze-log` |
| `android` | ساخت APK با keystore ثابت و `versionCode` = شماره run | `android-apk` |
| `windows` | ساخت ویندوز، کپی `server` با `node_modules`، `node.exe` پرتابل و تست دود آن | `windows-release` |

`android` و `windows` فقط بعد از موفقیت `server-test` اجرا می‌شوند.

## ۱۰. پروتکل WebSocket (JSON)

**کلاینت → سرور**

| type | فیلدها | توضیح |
|------|--------|-------|
| `join` | `name`, `publicKey` | ورود؛ `publicKey` کلید X25519 به‌صورت base64 (۳۲ بایت) |
| `list_rooms` | — | لیست روم‌ها |
| `create_room` | `name`, `password`?, `encryptionEnabled`? | ساخت روم؛ `password` حداقل ۴ نویسه و `encryptionEnabled` پیش‌فرض `true`. پاسخ `room_created` (همراه `ownerToken` فقط برای سازنده) |
| `join_room` | `roomId`, `publicKey`, `ownerToken`?, `password`? | ورود به روم؛ با `ownerToken` معتبر، مالکیت دوباره برقرار می‌شود. روم رمزدار بدون رمز درست هیچ چیز (نه اعضا، نه تاریخچه، نه کلید) برنمی‌گرداند. پاسخ `room_joined` |
| `set_room_password` | `roomId`, `ownerToken`, `password` | فقط مالک؛ رمز جدید (هش+salt، بدون اخراج اعضای حاضر) |
| `clear_room_password` | `roomId`, `ownerToken` | فقط مالک؛ برداشتن رمز |
| `set_room_settings` | `roomId`, `ownerToken`, `roomIcon`?, `deletedMessageMode`?, `encryptionEnabled`? | فقط مالک؛ روشن/خاموش کردن رمزنگاری سرتاسری هم از همین‌جا (پیام‌های قبلی شکل خودشان را نگه می‌دارند) |
| `leave_room` | `roomId` | خروج (روم حتی خالی شود باقی می‌ماند) |
| `delete_room` | `roomId`, `ownerToken` | فقط مالک؛ حذف روم، پیام‌ها و اعضا |
| `rename_room` | `roomId`, `ownerToken`, `newName` | فقط مالک؛ تغییر نام |
| `kick_member` | `roomId`, `ownerToken`, `targetClientId` | فقط مالک؛ اخراج عضو (مالک قابل اخراج نیست) |
| `message` | `roomId`, `id`, `iv`, `ciphertext`, `mac`, `timestamp` — یا در روم بدون رمزنگاری: `text` | پیام؛ روم رمزنگاری‌شده فقط پاکت می‌پذیرد و روم بدون رمزنگاری فقط متن ساده |
| `wrapped_key` | `roomId`, `toId`, `iv`, `ciphertext`, `mac` | کلید روم wrap‌شده برای `toId` |
| `game_lobby_create` | `roomId`, `gameId`, `minPlayers`?, `maxPlayers`? (پیش‌فرض ۲ و ۸، سقف ۳۲) | ساخت لابی بازی؛ سازنده admin و اولین بازیکن می‌شود |
| `game_lobby_list` | `roomId` | فهرست لابی‌های فعال روم |
| `game_lobby_join` | `lobbyId`, `spectator`? | گرفتن صندلی؛ اگر پر بود به صف می‌رود و بازی در جریان فقط تماشا |
| `game_lobby_queue` | `lobbyId` | درخواست صندلی/صف به‌صورت صریح |
| `game_lobby_leave` | `lobbyId` | ترک لابی؛ صندلی خالی از سر صف پر می‌شود |
| `game_lobby_start` | `lobbyId` | فقط admin و فقط به‌عنوان بازیکن؛ صف به تماشاگر تبدیل می‌شود |
| `game_lobby_delete` | `lobbyId` | فقط admin؛ لابی لغو می‌شود |
| `game_lobby_state` | `lobbyId` | گرفتن وضعیت یک لابی |

**سرور → کلاینت**

| type | فیلدها |
|------|--------|
| `welcome` | `clientId` |
| `rooms` | `rooms: [{id, name, memberCount, ownerId, hasPassword, encryptionEnabled}]` (روم خالی هم با `memberCount: 0` دیده می‌شود؛ رمز و hash هیچ‌وقت فرستاده نمی‌شوند) |
| `room_created` | `room: {id, name, memberCount, ownerId, hasPassword, encryptionEnabled}`, `ownerToken` (فقط برای سازنده) |
| `room_joined` | `roomId`, `name`, `keyHolderId`, `isOwner`, `hasPassword`, `encryptionEnabled`, `members: [{clientId, name, publicKey, isOwner, isGuest}]`, `history` |
| `room_password_changed` | `roomId`, `hasPassword` (اعضای حاضر بیرون نمی‌روند) |
| `game_lobbies` | `roomId`, `lobbies: [{lobbyId, gameId, adminId, minPlayers, maxPlayers, status, players, queue, spectators}]` |
| `game_lobby_created` | `lobby` (همان ساختار؛ فقط برای سازنده، تا `lobbyId` را بداند) |
| `game_lobby_state` | `lobby` (به همهٔ اعضای روم، با هر تغییر) |
| `game_lobby_closed` | `roomId`, `lobbyId`, `reason` (`empty` یا `deleted`) |
| `room_settings_updated` | `roomId`, `roomIcon`, `deletedMessageMode`, `encryptionEnabled` |
| `member_joined` | `roomId`, `member`, `keyHolderId` |
| `member_left` | `roomId`, `clientId` |
| `message` | `roomId`, `id`, `senderId`, `senderName`, `senderGuest`, `senderOwner`, `timestamp` و یا `iv`,`ciphertext`,`mac` (روم رمزنگاری‌شده، `encrypted: true`) یا `text` (روم بدون رمزنگاری، `encrypted: false`) |
| `wrapped_key` | `roomId`, `fromId`, `toId`, `iv`, `ciphertext`, `mac` |
| `room_deleted` | `roomId` (وقتی مالک روم را حذف کند) |
| `room_renamed` | `roomId`, `name` |
| `member_kicked` | `roomId`, `clientId` (به خود عضو اخراج‌شده و بقیه اعضا) |
| `error` | `message`, `code`? — کدهای رمز: `ROOM_PASSWORD_REQUIRED`, `ROOM_PASSWORD_INVALID`, `PASSWORD_TOO_SHORT`, `PASSWORD_TOO_LONG` |

محدودیت‌ها: نام کاربر ۳۲ کاراکتر، نام روم ۵۰ کاراکتر، ciphertext حداکثر ۴۰۹۶ کاراکتر base64، و ۱۰۰ پیام آخر هر روم در حافظه.

---

# English summary

**L Chat** is a Flutter app (Windows and Android) that talks to a WebSocket host on the LAN. Messages are end-to-end encrypted by default: the server stores and relays only ciphertext, kept in RAM with a cap of 100 messages per room. A room owner can turn that encryption off per room (a loud warning says the host can then read new messages, and messages encrypted before stay encrypted), and a room can carry a password that only gates joining — the host keeps a salted hash of it, never the password itself. Rooms are kept in RAM when they become empty; only the owner can delete a room (`delete_room`), rename it, or remove members. The owner token is given only to the creator and is kept in RAM by the app for the session.

- **Windows bundle and start-hosting errors**: the release's `server/` folder carries `web/guest.html` and `node_modules/` (the build regenerates the guest page and fails if either is missing); a server without the page keeps running and answers 503 to browsers. Start-hosting errors show the last lines of `server-stderr.log`, and the settings screen has a "view server log" dialog with the path and a copy button.
- **Avatars**: 50 DiceBear PNGs (256x256, six styles, fixed seeds) are committed under `app/assets/avatars/` and generated by `scripts/avatars/generate-avatars.js`; licences and credits are in `app/assets/avatars/LICENSE.md` and `THIRD_PARTY_NOTICES.md`. The picker is a dialog with a responsive (3–8 column), scrollable, RTL-aware grid from the theme palette; choices persist on the device, travel with `join`, and show in messages, history, the member list and the rooms header. A null/invalid id falls back to the identity circle. The guest page loads the same PNGs from `/avatars/av_XX.png` and hides the image when a host has none.
- **The name always sits next to the avatar**: message bubbles, the member list, the rooms header and the guest page draw the small picture right beside the name and never instead of it; your own messages carry their name and a "you" tag too.
- **The avatar is decoration, not identity**: nothing in the app decides who wrote a message from an avatar — not in messages, members or games. Identity is the name plus the permanent device code, so two people may pick the same picture with no effect.
- **Identity after a restart**: the connection id (`clientId`) is new on every connection, so "my message" is decided by the permanent per-device code (`U-…` in secure storage) in `app/lib/services/identity_match.dart`, tested in `app/test/identity_match_test.dart`; your own messages stay yours after closing and reopening the app.
- The host-creation title says "host the chat on this device" in every language, not "phone".
- **Glass theme (iOS-like)**: aurora gradient with drifting light orbs, real `BackdropFilter` panels with a thin light edge and inner highlight, iOS-blue own bubbles with white text, and opaque blended colours for dialogs, menus and dropdowns so nothing shows through. The settings screen is split into separate cards with their own spacing, so no control overlaps another label.
- **Telegram theme**: `#2AABEE` header, classic light-green outgoing bubbles, white incoming bubbles, asymmetric corners, subtle ticks, and six real wallpapers (sky, mint, lilac, sunset, night, light grey) built from soft gradients with the faint Telegram doodle pattern; sky is the default.
- **Background labels**: every background id has an fa/en name and the UI falls back to a readable name built from the id, so a raw key such as `bg_aurora` is never shown.
- **Name**: the display name is **L Chat** on Android (`android:label`), Windows (window title and Runner metadata, patched by `scripts/generate_platforms.sh`), the browser guest page and the UI; the applicationId, package name and internal project name are unchanged.
- **Server address checks**: a port outside 1..65535 (or an unreadable host) is refused before dialling with the platform default offered, a port other than 8080 shows a hint with "use port 8080", and a saved LAN IP that no longer matches the device offers "use current IP". Every connection error carries the 8080/is-the-server-on/reset advice, and Reset still returns to the platform default. Logic lives in `app/lib/services/host_address.dart` and is unit-tested in `app/test/host_address_test.dart`.
- **Guests are chat-and-files only**: the guest page has no room creation form, no management and no games; it keeps the plain light/dark theme, and guests can send files up to 8 MB encrypted with the room key. Both clients badge the room owner (👑) and guests (🌐) next to names, from `senderOwner`/`senderGuest`/`isGuest`.
- **In-app audio and video**: audio and video messages play inside the app (media_kit on Android and Windows) with play/pause, seek, mute, fullscreen and close; the decrypted file lives in the temp cache only until the player closes.
- **Durable offline queue**: messages written without a host are sealed on disk with a device key from secure storage (never plaintext, even in rooms without end-to-end encryption), re-encrypted with the new session's sender id when the connection is back, and can be retried or deleted from the composer.
- **Games and lobbies**: the chat header has a gamepad button next to the pin. It opens a sheet with the bundled games and the active lobbies of the room; the host implements the lobby protocol (`game_lobby_create/list/join/queue/leave/start/delete/state/watch`) with capacity, a waiting queue, spectators, queue-to-player promotion and admin-only start/delete, and the app mirrors it through `GameLobby`/`GameLobbyStatus`/`GameLobbyController`.
- **Chess** (`app/lib/games/chess/`): a complete rules engine (`chess_engine.dart`, perft-validated: `20/400/8902`, Kiwipete `48/2039`, `14/191/2812`, `6/264/9467`), an alpha-beta opponent with four levels and quiescence (`chess_ai.dart`), canvas-drawn pieces (`chess_pieces.dart`) and four board sets (`chess_board.dart`). One screen (`chess_screen.dart`) holds everything: play the computer, two people on one device, and online tables of the room — the lobby (create/join/leave), watching a table, the move list, the clocks, draw offers, resignation, rematch with swapped colours and the promotion picker all live inside the game screen, never in a separate one. Two builds ship from the one controller: the **Android build** (full-width board, seat strips above and below, bottom-sheet menus, haptic tap on every move — firmer for a capture or a check) and the **Windows build** (board on the left, always-visible side bar with clocks, moves, tables and actions on the right, an edge you drag to resize it, right-click for the menu and the keys `F` flip, `M` tables/moves, `H` hint, `N` new game, `R` resign, `U` take back, `C` copy, `Esc` close). A local two-player game has **no take-back** button, as asked; take-back exists only against the computer. The online game runs on the host protocol in both hosts (`chess_move`, `chess_command`, `game_lobby_watch`), keeps the clocks on the host (a `finish` claim is only accepted in the last 2.5 s of the loser's clock), ends an abandoned table, swaps colours on a rematch, and lets the room watch; guests are blocked from every chess and lobby message type.
- **Server** (`server/`): Node.js + `ws`. Run `npm install && npm start`, `npm test` runs the protocol tests.
- **Windows build**: the release folder contains `server/` with `node_modules` and a portable `node.exe`. The app starts the bundled server (hidden) when port 8080 is closed and it points to this machine. It shows the LAN address to share.
- **Android**: connects only; it never runs a host.
- **First run**: enter host, name, theme and language. They are saved after a successful connection. Later launches connect automatically; errors offer retry and edit.
- **Themes**: "hacker" (neon green, monospace, animated grid), "clean" (light, blue), **glass** (iOS-style frosted panels over an aurora), **telegram** (blue header, green outgoing bubbles, doodle wallpapers), plus blue-pink, mono, normal dark and neon light. **Languages**: Persian (RTL) and English (LTR).
- **Crypto**: X25519 keys per device (private key in secure storage). The room key is a random AES-256-GCM key created by the first member and wrapped for each new member with X25519 + HKDF-SHA256 + AES-GCM. Messages are AES-256-GCM with AAD = roomId, senderId, timestamp.
- **Unread, notifications, search**: per-room unread badges (mention dot included) from a read position in secure storage; Android system notifications plus an in-app Windows banner (body text off by default); `@mentions` for room members; global search over rooms, people and message text, and search inside a room (`Ctrl+F`), all decrypted in memory only.
- **Links and data**: room links (`localchat://room?host=…&id=…&name=…`), a passphrase-sealed backup (`.lcbackup`, PBKDF2 + AES-256-GCM) of rooms, keys and history, a device-data section that lists and removes a room's local copy, an in-app image viewer, Windows drag & drop, an in-memory offline outbox, delivery/read ticks, and host clock synchronisation for display and ordering.
- **Limits**: public keys are relayed by the server without out-of-band verification (no safety codes yet), and usernames and timestamps are visible to the server. The queued-message key lives in secure storage, so an undelivered message is lost if the device wipes that key.
- **CI**: server tests, Android APK, and the Windows bundle with a smoke test of the bundled Node.js.
