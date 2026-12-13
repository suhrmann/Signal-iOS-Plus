# Signal-iOS Fork: Siri-/CarPlay-Messaging

Basis: `signalapp/Signal-iOS` Commit `6303e7f` (10.12.2026).
Status: **ungetestet, nicht kompiliert.** Geschrieben ohne Xcode, gegen den Quellcode des Commits und Apples Dokumentation geprüft.

## Was der Patch macht

Apple verlangt für Messenger in CarPlay drei SiriKit-Intents (CarPlay Developer Guide, Kategorie „Communication“). Upstream-Signal meldet nur Intents an das System (Donations), verarbeitet aber keinen davon.

| Intent | Funktion |
|---|---|
| `INSearchForMessagesIntent` | „Lies meine neuen Signal-Nachrichten vor“ – liefert ungelesene Nachrichten (max. 20, ohne stummgeschaltete Chats, Nachrichtenanfragen und Story-Antworten). Vorher werden bis zu 5 s lang neue Nachrichten vom Server abgerufen. |
| `INSendMessageIntent` | Diktierte Nachricht senden: Antwort auf vorgelesene Nachricht, an einen Kontakt (Abgleich über Telefonnummer, Signal-ID oder Name) oder an eine Gruppe nach Name. Danach wird der Chat als gelesen markiert. |
| `INSetMessageAttributeIntent` | Vorgelesene Nachrichten als gelesen markieren, inklusive Lesebestätigungen wie in der App. |

Die Benachrichtigungseinstellungen werden beachtet: Bei „Nur Name“ bzw. „Kein Name, kein Inhalt“ liest Siri keinen Inhalt bzw. keinen Absender vor. Die App-eigene Bildschirmsperre (Face ID in Signal) wird von Siri **nicht** abgefragt, es zählt nur die Gerätesperre von iOS.

## Architektur

- `SignalServiceKit/Siri/SiriMessagingStore.swift`: Datenzugriff. Nutzt modulinterne Signal-APIs (`ThreadFinder`, `InteractionFinder`, `notificationPreviewText`, `receiptManager.markAsReadLocally`, `BackgroundMessageFetcher`). Das Senden folgt derselben Pipeline wie „Antworten“ in der Benachrichtigung (`NotificationActionHandler.reply`), nur ohne Zitat.
- `Signal/Siri/SiriMessagingIntentHandler.swift`: SiriKit-Handler. Verarbeitet die Intents in der Haupt-App über `application(_:handlerFor:)` (iOS 14+), ohne eigene Intents-Extension.
- Geänderte Upstream-Dateien (minimal): `AppDelegate.swift`, `AppLifecycleManager.swift` (Handler-Weiterleitung, einmalige Siri-Berechtigungsabfrage), `Signal-Info.plist` (`INIntentsSupported`, `NSSiriUsageDescription`), beide `.entitlements` (`com.apple.developer.siri`).
- Neue Dateien muss man nicht im Xcode-Projekt eintragen, weil das Projekt synchronisierte Ordner nutzt (`PBXFileSystemSynchronizedRootGroup`).

## Bauen

1. `git clone https://github.com/signalapp/Signal-iOS && cd Signal-iOS && git checkout 6303e7f`
2. `git apply signal-ios-siri-carplay.patch`
3. Weiter nach `BUILDING.md`: Team setzen, `SIGNAL_BUNDLEID_PREFIX` auf ein eigenes Präfix ändern.
4. Im Developer-Portal für die App-ID die Capability **SiriKit** aktivieren. Dafür braucht es einen bezahlten Account, mit einem kostenlosen Personal Team geht das nicht.
5. Auf Compiler-Warnungen „nearly matches optional requirement“ achten. Sie bedeuten, dass eine Handler-Methode die Protokollsignatur verfehlt und nie aufgerufen wird.

Für CarPlay zusätzlich: Laut CarPlay Developer Guide braucht jede CarPlay-App eine Berechtigung ihrer Kategorie. Für Messenger ist das `com.apple.developer.carplay-communication` (seit iOS 14), das man bei Apple beantragen muss. Erst nach der Freigabe trägt man sie in `Signal/Signal.entitlements` ein. Ohne die Berechtigung funktioniert Siri auf dem iPhone und über AirPods, wenn man aktiv fragt. Ob Siri im Auto ohne sie Signal-Nachrichten vorliest, ist nicht geklärt.

## Bekannte Grenzen

- **Keine Push-Benachrichtigungen.** APNs-Pushes von Signals Servern funktionieren nur mit Signals Signaturzertifikat (siehe `BUILDING.md`, „Known issues“). Der Fork bekommt keine Benachrichtigungen im Hintergrund, also auch keine angesagten Nachrichten. Neue Nachrichten gibt es nur, wenn die App läuft, beim Hintergrundabruf von iOS oder beim Vorlesen-Befehl (Abruf mit 5 s Timeout). Das ist der größte Haken und lässt sich ohne eigenen Server nicht lösen.
- Keine Konversationsliste auf dem CarPlay-Display (`CPListTemplate` mit Message Items gibt es erst ab iOS 26 und nur mit CarPlay-Berechtigung).
- Siri sucht nur in ungelesenen Nachrichten; ältere Nachrichten werden nicht durchsucht.
- Siri findet nur Personen und Gruppen, mit denen schon ein Chat besteht (Abgleich über Telefonnummer, Signal-ID oder Name, Namen in den 1000 neuesten Chats). An Kontakte ohne bestehenden Chat kann Siri nichts senden.
- Gruppen-Story-Antworten werden weder vorgelesen noch per Siri beantwortet.
- Marke: Name und Logo „Signal“ dürfen in einem verteilten Fork nicht verwendet werden. Für reines Sideloading auf eigene Geräte ist das unkritisch, vor einer Weitergabe aber Display-Name und Icon ändern.
