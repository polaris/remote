// Systemhandbuch: remote, typed msgpack-rpc for C++20.
// Build from the repository root, because the handbook reads the sources:
//     typst compile --root . docs/handbuch/handbuch.typ
// The guided tour through the code is docs/tour/tour.typ.

#import "../vorlage.typ": *

#show: dokument.with(
  titel: "remote",
  untertitel: "Systemhandbuch: typisiertes msgpack-rpc für C++20 auf Boost.Asio",
  autor: "Jan Deinhard",
  datum: "Dezember 2026",
  stand: "Stand: nach Version 0.4.0",
)

#include "kapitel/01-ueberblick.typ"
#include "kapitel/02-grundlagen.typ"
#include "kapitel/03-architektur.typ"
#include "kapitel/04-protokoll.typ"
#include "kapitel/05-verbindung.typ"
#include "kapitel/06-sitzung.typ"
#include "kapitel/07-client.typ"
#include "kapitel/08-server.typ"
#include "kapitel/09-peer.typ"
#include "kapitel/10-streams.typ"
#include "kapitel/11-nebenlaeufigkeit.typ"
#include "kapitel/12-lebensdauer.typ"
#include "kapitel/13-fehler.typ"
#include "kapitel/14-techniken.typ"
#include "kapitel/15-werkzeuge.typ"
#include "kapitel/16-entscheidungen.typ"
#include "kapitel/17-ausblick.typ"
#include "kapitel/18-antworten.typ"
