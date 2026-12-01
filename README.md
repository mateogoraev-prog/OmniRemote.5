# OmniRemote

Универсальный пульт для iPhone: свои коды (текст/HEX/Base64) + отправка через HTTP, TCP, UDP, Wake-on-LAN, Bluetooth LE.

Три файла проекта:
- project.yml
- Sources/OmniRemote.swift
- .github/workflows/build-ipa.yml  (копия лежит рядом как WORKFLOW_build-ipa.yml, если скрытая папка не видна)

Сборка: GitHub → Actions → Build unsigned IPA → Run workflow → скачать артефакт OmniRemote-unsigned-ipa → подписать в Gbox.
Если сборка упала: скачать артефакт build-log и прислать текст ошибки.
