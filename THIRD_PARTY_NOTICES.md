# Сторонние компоненты MultiVPN

Лицензия MIT распространяется на код и документацию MultiVPN. Сторонние компоненты используются на условиях их правообладателей. При первом запуске `MultiVpn.ps1` загружает пакеты напрямую с официальных площадок. Локальный каталог `openconnect/` исключён из Git.

## Пакеты автозагрузки

| Компонент | Сборка | Официальный пакет | SHA-256 |
|---|---|---|---|
| OpenConnect CLI | v9.21, Windows x64, MinGW64/GnuTLS | [openconnect-installer-MinGW64-GnuTLS-v9.21.exe](https://gitlab.com/api/v4/projects/openconnect%2Fopenconnect/jobs/14877945032/artifacts/openconnect-installer-MinGW64-GnuTLS-v9.21.exe) | `6EE9E8EB9BC59EF70BB0717DF7F99703F8A2CCD11D8E45D58A61F9A2E6EF7D00` |
| 7-Zip | 26.05, Windows x64, MSI | [7z2605-x64.msi](https://www.7-zip.org/a/7z2605-x64.msi) | `3FE4AB99FA15629C652944309A2B2BC6E41FC933FC6B63F5DF1EBCF3AEA68263` |

OpenConnect запускается как отдельное приложение. MultiVPN извлекает из официального установщика OpenConnect CLI, библиотеки, `vpnc-script-win.js` и Wintun 0.14.1 AMD64. Временная копия 7-Zip используется для распаковки, после чего удаляется вместе со скачанными пакетами.

- **OpenConnect** распространяется преимущественно по GNU LGPL 2.1 с дополнительными уведомлениями BSD для отдельных частей. [Условия OpenConnect](https://www.infradead.org/openconnect/licence.html) · [Исходники v9.21](https://gitlab.com/openconnect/openconnect/-/tree/v9.21)
- **`vpnc-script-win.js`** входит в проект `vpnc-scripts`, который публикуется по GNU GPL v2.0 или более поздней версии. Ревизия скрипта указана в заголовке файла из установщика. [Лицензия vpnc-scripts](https://gitlab.com/openconnect/vpnc-scripts/-/blob/master/COPYING)
- **Wintun 0.14.1 AMD64** — готовая DLL из официального архива WireGuard LLC. Для неё действует Prebuilt Binaries License. [Рецепт сборки OpenConnect v9.21](https://gitlab.com/openconnect/openconnect/-/blob/v9.21/Makefile.am) · [Условия для готовой DLL](https://git.zx2c4.com/wintun/tree/prebuilt-binaries-license.txt)
- **7-Zip** распространяется преимущественно по GNU LGPL. Для частей `7z.dll` действуют также условия BSD и ограничение unRAR. [Условия 7-Zip 26.05](https://github.com/ip7z/7zip/blob/26.05/DOC/License.txt) · [Релиз и исходники](https://github.com/ip7z/7zip/releases/tag/26.05)

## Публикация MultiVPN

Включайте в архивы MultiVPN его код, документацию и `LICENSE`. Формируйте архивы из отслеживаемых файлов Git, чтобы в них случайно не попадали локальный `openconnect/`, настройки или журналы. При обновлении автозагрузки меняйте ссылку и SHA-256 в `MultiVpn.ps1` и в таблице выше.

Если проект начнёт размещать копии установщиков, собранных пакетов или отдельных библиотек, для такой поставки нужно проверить условия каждого файла, приложить требуемые лицензии и уведомления и предоставить соответствующие исходники там, где это требуется. Отдельно проверьте прежние релизы и историю Git на наличие ранее опубликованного комплекта. [Условия OpenConnect](https://www.infradead.org/openconnect/licence.html) · [Удаление файлов из истории Git](https://docs.github.com/en/repositories/working-with-files/managing-large-files/about-large-files-on-github)
