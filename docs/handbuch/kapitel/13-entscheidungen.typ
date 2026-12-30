#import "../../vorlage.typ": *

// The tables are longer than a page: let them break.
#show figure.where(kind: table): set block(breakable: true)

= Entscheidungen und Funde <kap-entscheidungen>

Dieses Kapitel sammelt zum Nachschlagen, was die übrigen Kapitel ausführlich erklären: die Entscheidungen, die `remote` prägen, und die Funde aus Reviews, die zu Änderungen geführt haben. Jede Zeile nennt das Kapitel, in dem es steht.

== Entscheidungen

#figure(
  table(
    columns: (auto, 1fr, 1.2fr, auto),
    table.header[Nr.][Entscheidung][Wichtigster Grund][Kap.],
    table.cell(colspan: 4, text(weight: "bold")[API]),
    [E1], [Prozeduren als `procedure<R(Args...)>`-Objekte in einem gemeinsamen Header, keine IDL.], [Beide Seiten prüft der Compiler gegen dieselbe Signatur; kein Generator im Build.], [1, 11],
    [E2], [Prozedurnamen nur zur Übersetzungszeit (`consteval`).], [Der `string_view` kann nicht hängen.], [11],
    [E3], [Argumente beim Binden serialisieren.], [Temporäre Argumente müssen nicht überleben; der Rest kennt keine Typen.], [4],
    [E4], [Jede Operation über `co_spawn` mit Completion Token.], [Eine API für `co_await`, Future und Callback; Abbruch ohne eigenen Code.], [2, 6],
    [E5], [Fehler als `exception_ptr` mit `system_error`.], [Code und Meldung des Servers bleiben zusammen.], [10],
    [E6], [`client` und `server` als nicht kopierbare, nicht verschiebbare Griffe mit `shared_ptr` auf die Implementierung.], [Coroutinen überleben den Griff; kein Zustand „verschoben“.], [3, 9],
    table.cell(colspan: 4, text(weight: "bold")[Protokoll]),
    [E7], [Reines msgpack-rpc, Fehlerobjekt `[code, message]`, großzügig beim Lesen.], [Offen für andere Sprachen; Code prüfbar, Meldung lesbar.], [4],
    [E8], [Methodenname als `string_view`, heterogene Suche.], [Keine Speicheranforderung je Anfrage.], [4, 11],
    table.cell(colspan: 4, text(weight: "bold")[Transport]),
    [E9], [`TCP_NODELAY`.], [Nagle plus verzögerte ACKs kosten Latenz bei kleinen Nachrichten.], [5],
    [E10], [Erst zerlegen, dann lesen; Größe selbst zählen, auch gepufferte Nutzlast.], [Mehrere Nachrichten je Lesevorgang; msgpack kennt keine Nachrichtengröße.], [5],
    [E11], [Grenzen für Elemente und Tiefe über `unpack_limit`.], [msgpack fordert beim Lesen des Kopfes an; wenige Bytes konnten Gigabytes anfordern.], [5],
    [E12], [Nur Werte ab 64 KiB verweisen in den Lesepuffer.], [Kleine Werte halten keine ganzen Puffer fest.], [5],
    [E13], [Schreib-Queue mit höchstens einem `async_write`.], [Gleichzeitige Schreibvorgänge würden Nachrichten verschränken.], [5],
    table.cell(colspan: 4, text(weight: "bold")[Client]),
    [E14], [Ein Timer als Signal für jeden wartenden Aufruf.], [Frist, Aufwecken und Abbruch an einem Wartepunkt.], [6],
    [E15], [`pending_call` im Frame, roher Zeiger in der Tabelle, `scope_exit`.], [Keine Speicheranforderung je Aufruf; Austragen auf jedem Weg.], [6, 9],
    [E16], [msgid auf dem Thread des Aufrufers, atomar mit `relaxed`.], [Die Anfrage wird dort gepackt; nur Eindeutigkeit zählt.], [6],
    [E17], [Belegte msgid: Fehler `msgid_in_use`.], [Keine Verwechslung von Antworten; Neupacken wäre aufwendig.], [6],
    [E18], [Fristen lokal; `with_timeout` ersetzt `call_timeout`, null schaltet ab.], [Einfaches Modell; der Server erfährt nichts von der Frist.], [6],
    table.cell(colspan: 4, text(weight: "bold")[Server]),
    [E19], [Registrieren nur vor dem Start.], [`handlers_` ohne Lock lesen.], [7, 8],
    [E20], [Argumente vor dem Handler umwandeln.], [`invalid_arguments` statt `procedure_failed`.], [7],
    [E21], [Handler in `shared_ptr` und `std::function`.], [Ein Typ für alle Handler; auch nicht kopierbare Handler.], [7],
    [E22], [Eine Coroutine je Anfrage.], [Kein Head-of-Line-Blocking; Antworten in beliebiger Reihenfolge.], [7],
    [E23], [Ein Strand je Verbindung, ein Mutex nur für die Verbindungstabelle.], [Kein Lock im Datenpfad; Verbindungen laufen parallel.], [8],
    [E24], [Bei Fehlern der Annahme 100 ms warten.], [Keine enge Schleife, wenn Dateideskriptoren fehlen.], [7],
    table.cell(colspan: 4, text(weight: "bold")[Werkzeuge]),
    [E25], [Werkzeuge fest in `requirements.txt`, CI mit Sanitizern und clang-tidy als Fehler.], [Lokal und CI prüfen gleich; Lebensdauer- und Wettlauffehler früh finden.], [12],
    [E26], [Codeauszüge der Dokumentation über Anker.], [Die Dokumentation folgt dem Code oder lässt sich nicht bauen.], [12],
  ),
  caption: [Alle Entscheidungen. Die mit eigenem Kasten in den Kapiteln: E3, E5 bis E8, E9, E11 bis E14, E17, E19, E22.],
)

== Funde

Die Funde stammen aus Reviews des Codes, die meisten aus dem Lernleitfaden „remote, Inside Out“ zum Stand 619a02d, einige aus der Arbeit an Version 0.3.0 und an diesem Handbuch. *Behoben* heißt, eine Änderung beseitigt die Ursache. *Dokumentiert* heißt, das Verhalten ist beabsichtigt oder unschädlich und jetzt beschrieben. *Offen* heißt, es gibt noch keine Änderung.

#figure(
  table(
    columns: (auto, 1fr, 1.2fr, auto),
    table.header[Nr.][Fund][Änderung][Stand],
    [F1], [Die Nachrichtengröße begrenzte den Speicher nicht: msgpack fordert beim Lesen eines Kopfes an, fünf Bytes forderten 96 GiB an.], [`unpack_limit` mit `max_elements` und Tiefe 32 (E11).], [behoben],
    [F2], [Überlauf der msgid konnte eine Antwort dem falschen Aufruf zustellen.], [`emplace` geprüft, Fehler `msgid_in_use` (E17).], [behoben],
    [F3], [Laufende Anfragen hielten ganze Lesepuffer fest, weil jeder String in den Puffer verwies.], [Referenzen erst ab 64 KiB (E12).], [behoben in 0.3.0],
    [F4], [Die Grenzen änderten das Verhalten für Nutzer, die Version blieb 0.2.0, obwohl das CMake-Paket `SameMinorVersion` angibt.], [Version 0.3.0 und `CHANGELOG.md`.], [behoben in 0.3.0],
    [F5], [Ein zweites `start()` startete zwei Annahmeschleifen.], [`std::logic_error`.], [behoben],
    [F6], [Eine doppelte Registrierung ersetzte stillschweigend den ersten Handler.], [`try_emplace` und `std::logic_error`.], [behoben],
    [F7], [Jede Anfrage forderte einen `std::string` für den Methodennamen an.], [`string_view` und heterogene Suche (E8).], [behoben in 0.3.0],
    [F8], [Ein `procedure` aus einem temporären `std::string` hielt einen hängenden `string_view`.], [`consteval`-Konstruktor (E2).], [behoben in 0.3.0],
    [F9], [`client.h` nutzte `<optional>` und `<chrono>`, ohne sie einzubinden.], [Includes ergänzt.], [behoben in 0.3.0],
    [F10], [`get_executor` war beim Client `noexcept`, beim Server nicht.], [Beide `noexcept`.], [behoben in 0.3.0],
    [F11], [Der Test für `max_elements` prüfte nur, dass irgendein Fehler kam; Tests für die Untergrenze 4 und für Grenzen auf dem Client fehlten.], [Test prüft `eof`/`connection_reset`; zwei neue Tests, gegen den Code ohne Untergrenze scheitern gesehen.], [behoben in 0.3.0],
    [F12], [Der erste Test der Tiefe bestand auch ohne Grenze.], [Verschachtelung in eine gültige Anfrage verpackt.], [behoben],
    [F13], [Die Grenzen für `str`, `bin` und `ext` in `unpack_limit` prüft msgpack nur bei kopierten Werten.], [Kommentar im Code und @kap-verbindung-grenzen: Die Zählung in `receive()` begrenzt alle Werte.], [dokumentiert],
    [F14], [README: sprachliche Fehler, `with_timeout` nicht beschrieben.], [README überarbeitet.], [behoben in 0.3.0],
    [F15], [Kein Gegendruck: Anfragen und Antworten werden ohne Schranke gepuffert.], [--], [offen, @kap-ausblick],
    [F16], [Synchrone Handler blockieren den Strand ihrer Verbindung.], [--], [offen, @kap-ausblick],
    [F17], [`add(1.5, 2)` übersetzt, weil `operator()` die üblichen Umwandlungen zulässt.], [--], [offen, @kap-ausblick],
  ),
  caption: [Funde und ihr Stand.],
)

#fragen(
  [Welche drei Entscheidungen hältst du für die wichtigsten, und warum?],
  [Welcher Fund war der schwerste, und wie wurde er entdeckt?],
  [Warum gehört zu einer Änderung der Grenzen eine neue Minor-Version?],
)
