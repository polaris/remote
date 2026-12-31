#import "../../../vorlage.typ": *

== Zu Kapitel 16: Entscheidungen und Funde <antworten-16>

#fa(1)[Welche drei Entscheidungen prägen `remote` am stärksten, und warum?][
Eine mögliche Antwort: E1, Prozeduren als typisierte Objekte, weil die ganze Schnittstelle darauf aufbaut und der Compiler beide Seiten gegen dieselbe Signatur prüft. E37, eine Sitzung für beide Enden, weil sie Rückrufe über Peers, Abbruch über die Leitung, Gegendruck und Streams an einer Stelle möglich machte. E23, ein Strand je Verbindung, weil sie die Nebenläufigkeit ohne Lock im Datenpfad trägt. Gute Antworten begründen mit den Alternativen und dem, was diese gekostet hätten.
]

#fa(2)[Welcher Fund war der schwerste, und wie wurde er entdeckt?][
F1: Fünf Bytes ließen den Unpacker bis zu 96 GiB anfordern. Entdeckt wurde er im Review durch die Frage, wann msgpack Speicher anfordert, bestätigt mit einem Test auf Byte-Ebene. Seit 0.4.0 ist belegt, dass ein Fuzzer ihn ebenfalls gefunden hätte: Ohne die Grenzen findet `fuzz_receive` ihn in einer Sekunde. Unter den Funden von 0.4.0 ist F21 der heimtückischste, ein Wettlauf, der nur unter Linux und nur mit ThreadSanitizer auffiel.
]

#fa(3)[Warum gehört zu einer Änderung der Grenzen eine neue Minor-Version?][
Sie ändert das Verhalten für bestehende Nutzer: Nachrichten, die vorher durchgingen, werden abgelehnt. Das CMake-Paket kennzeichnet mit `SameMinorVersion`, dass innerhalb einer Minor-Version Verträglichkeit gilt, also muss eine solche Änderung die Minor-Version erhöhen. Aus demselben Grund ist 0.4.0 eine neue Minor-Version: Die Deklaration einer Prozedur und die reservierten Namen ändern die Schnittstelle.
]

#fa(4)[Welche Funde von 0.4.0 zeigten sich nur auf einer Plattform oder nur mit einem bestimmten Werkzeug, und was folgt daraus für die CI?][
Nur mit MSVC: F24, F25 und F26; nur unter Windows: F27; nur mit GCC und MSVC: F23; nur im optimierten Build mit GCC: F22; nur mit LeakSanitizer unter Linux: F20; nur mit ThreadSanitizer: F21; nur mit dem Analysator gegen libstdc++: F28, ein Fehlalarm; nur mit Clang 23: F32. Daraus folgt: Die CI muss auf allen unterstützten Plattformen und mit allen Werkzeugen bauen und testen, mit Warnungen als Fehlern, und ein fehlgeschlagener Job darf die anderen nicht abbrechen. Ein grüner Build auf dem eigenen Rechner sagt wenig.
]

#fa(5)[Welche Entscheidungen von 0.3.0 hat 0.4.0 geändert, und was war jeweils der Anlass?][
E2: Der Name ist Template-Argument statt Argument eines `consteval`-Konstruktors, damit er Teil des Typs ist und `service` doppelte Namen ablehnen kann. E4: `async_compose` statt `co_spawn` für Aufrufe, damit Executor, Allocator und Abbruch des Handlers gelten; daraus folgt E15, der Zustand im Speicher seines Allocators. E13: sammelndes Schreiben, für den Durchsatz mit Pipelining. E16 und E17: IDs auf dem Strand, belegte überspringen, weil eine Sitzung für beide Enden die IDs verwaltet und späte Antworten keinen späteren Aufruf erreichen sollen (F18). E19: eine eingefrorene, geteilte Tabelle, auch beim Client. E21: `unique_function` statt `shared_ptr` und `std::function`. E25: Fuzzing in der CI. Der Anlass war meist eine Grenze oder Erweiterung, die @kap-ausblick in 0.3.0 nannte.
]
