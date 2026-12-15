# Changelog

## 1.7.6

- New: when Luxeia Home can't be opened, its screen has a Try again button.
  Touch displays have no refresh of their own, so until now the only way
  to start again was restarting the display from its settings or
  unplugging it.
- Better: if it still can't open after a few tries (about two minutes), it
  starts afresh by itself. Before, it kept trying the same way it started,
  so a fix in a new add-on only reached a display once someone restarted it.
  Displays that are already stuck need one last restart to pick this up.
- Better: the log says which build is installed when the add-on starts or
  is asked to check ("Up to date: build-… (a test home)"), for the phone
  app and for touch displays and wall tablets where a home has them. Before,
  a home with nothing new said nothing, so its log couldn't be told apart
  from one that hadn't checked.

## 1.7.5

- New: the health report also says when Luxeia Home couldn't open on this
  home's phones, touch displays or wall tablets, from the lines the apps
  write in Home Assistant's log: which app, which step and the reason, never
  the message itself. If Home Assistant refused it, Luxeia is told at once,
  so a Home Assistant update that breaks something is seen before anyone
  rings.

## 1.7.4

- Fixed: after Home Assistant's December update, touch displays, wall
  tablets and anyone who can't change settings were stuck on "Can't reach
  Luxeia Home just now", and Home Assistant's log filled with "Luxeia Home
  opener: … step: find · no_addon: Luxeia Home isn't installed, or can't be
  seen". Home Assistant now lets only administrators use the request the
  opener used; it asks the new way (as Home Assistant's own add-on panels
  do), and the old way only on an older Home Assistant. If it still can't
  find the add-on, the log says what Home Assistant answered for each id.

## 1.7.3

- Better: the Update server option only takes one of Luxeia's own
  addresses (https://….luxeia.co.uk). Anything else is ignored, and the
  log says so, so this home's key can't be sent to another server.

## 1.7.2

- Better: built from Home Assistant's base image for a fixed Alpine release
  (3.24, or 3.22 on older 32-bit boards) instead of whatever is newest, so
  a home gets exactly what was tested.

## 1.7.1

- Fixed: until Luxeia's update server has been updated for wall tablets,
  1.7.0 logged "Wall tablets: Couldn't reach the update server … error:
  400" at every check and could report it to Luxeia as a problem with
  the home. It now takes that as "no wall tablets here", quietly.

## 1.7.0

- Ready for wall tablets: for a home with wall tablets set up on Luxeia's
  admin page, it also fetches the wall tablet dashboard (signed with its
  own key, approved separately) and shows it at
  /local/luxeia-tablet/index.html, which a tablet opens on its own and
  signs in to once. Homes without wall tablets are unchanged.

## 1.6.2

- Fixed: the health report said it "couldn't read everything (no access
  to Home Assistant)", and the heartbeat couldn't tell whether Home
  Assistant was answering. The add-on now finds the access Home
  Assistant gives it, which the add-on base image keeps in a file.

## 1.6.1

- Fixed: 1.6.0's health reports never reached Luxeia (Cloudflare turned
  away Python's own name for itself). They're sent with the add-on's own
  name now.
- If a health report can't be sent, the add-on's log says why, and says
  when the first one after a start has been sent.

## 1.6.0

- Every 30 minutes, tells Luxeia how the home is: Home Assistant's
  version and updates, how full its disk is, its newest backup, whether
  its add-ons are running, integrations that have stopped or need
  signing in again, and how many devices are offline (counts only, no
  names). It only reads: nothing can be changed in the home this way.
  It reads the Supervisor's information for that, which is why Home
  Assistant now lists the add-on as using it.

## 1.5.0

- Tells Luxeia every 5 minutes that the home is online and whether Home
  Assistant is answering, so Luxeia hears within minutes if a home goes
  offline. It only reports: nothing can be changed in the home this way.
  It asks Home Assistant's API for that, which is why Home Assistant now
  lists the add-on as using it.

## 1.4.2

- Touch displays can open Luxeia Home on their own: set the display to
  open /local/luxeia-display/index.html, sign in once, and it connects by
  itself, without Home Assistant's dashboard underneath (too slow on the
  4-inch display in a big home).
- Opening Luxeia Home gives up on a step that doesn't answer within 15
  seconds (it used to wait minutes), says which step it's on, and when it
  can't, says why in small print and in Home Assistant's log.

## 1.4.1

- Trusts the touch display dashboard's own signing key, so homes with
  touch displays can install it once a build is approved.

## 1.4.0

- Ready for Shelly Wall Displays: for a home with touch displays set up on
  Luxeia's admin page, it also fetches the touch display dashboard (signed
  with its own key, approved separately) and shows it at
  /local/luxeia-display/index.html for the displays' dashboard. Homes
  without displays are unchanged.

## 1.3.1

- Writing how its last check went can no longer get in the way of a new
  dashboard being swapped in at the same moment.

## 1.3.0

- A new home can be set up with a short set-up code from Luxeia's admin
  page (like ABCDE-23456) instead of copying a long key: type it into
  "Home key or set-up code" and the add-on swaps it for the home's key.
- Tells the Luxeia app how it's set up, for its set-up check in Settings ›
  Home system.

## 1.2.0

- Test homes check for an approved build every 15 minutes, so a build
  approved for them arrives within minutes; other homes still check once
  a night.
- Reports its own version to Luxeia's update server, so the admin page
  shows which homes still need the add-on's Update.

## 1.1.1

- The page the app opens on now fetches its instructions fresh every
  time, so a phone's saved copy can never keep looking for Luxeia Home in
  the wrong place (it tries every place Luxeia Home can be installed from).

## 1.1.0

- Installs from Luxeia's add-on store, so new versions appear here as an
  Update button.
- "Check for updates" in the app asks the add-on itself: no update
  automation is needed any more.
- The opener finds this add-on wherever it was installed from.

## 1.0.2

- A new web server that lets phones keep the app's files until the next
  update, so it opens in a second or two away from home.

## 1.0.1

- Updates only from Luxeia's update server (the GitHub route is gone).

## 1.0.0

- First version: serves the dashboard behind Home Assistant's sign-in,
  updates it with Luxeia's signed and approved builds, and keeps only the
  guest page public.
