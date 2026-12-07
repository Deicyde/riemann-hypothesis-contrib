import Lean.Data.Json.Elab
import Mathlib.Util.VersoRoles

/-!
# Citations as Literature Links annotations

A citation is Mathlib's role `{cite "key"}[place]` in the Verso docstring of a declaration, as in
`Reference: Milne, {cite "milne2006"}[Chapter I, Corollary 2.3].` The key is an entry of
`docs/references.bib` and the text in brackets is the place, as the work prints it. What else there
is to say about a citation is a line of `docs/literature-links/citations.jsonl`, a
[Literature Links](https://github.com/mathlib-initiative/literature-links) annotation whose object
names the declaration, as `location.declaration`, and whose subject has the key as `citation.id`
and the place as `title`.

This script writes one annotation for each role in the docstrings of `Lib`, `New`, `Statements` and
`Main` to `citations.jsonl` in a folder, sorted by `id` and then by declaration. Run it from the
root of the repository after `lake build`:

    CITATIONS_COMMIT=$(git rev-parse HEAD) lake env lean --run scripts/cite/Export.lean

`CITATIONS_COMMIT`, the commit that the Lean ends point to, is required. The folder is
`CITATIONS_OUT`, by default `citations`, and the repository `CITATIONS_REPO`. Arguments name the
modules to load in place of `Main`, as `scripts/cite/test.sh` does.

* The line of a role is exported completed: `citation` is the BibTeX entry as a CSL-JSON item,
  `identifiers` gets its arXiv identifier, zbMATH number and MathSciNet number, each Lean end gets
  its `module`, the repository as `uri` and the commit as `version`, and `id` is `key:place`,
  unless the line has one. Everything else is as in the file.
* A role without a line is exported bare: its subject is the entry's `url`, else the address of
  its DOI, arXiv identifier, zbMATH number or MathSciNet number, and the place is its `title` and
  its `location`.
* A line that belongs to no role, or two lines for one role, stop the export.
* The build only warns about a key that `docs/references.bib` lacks. The export stops on one, and
  on a cited entry without a well-formed `doi`, `zbl`, `mrnumber` or arXiv `eprint`, under which
  a catalogue lists the work.

The docstrings come from the compiled modules: this file is not a `module`, so `importModules`
loads the `.olean.server` and `.olean.private` files that hold them.
-/

open Lean

/-! ### The BibTeX file -/

/-- An entry of a BibTeX file: its type and field names in lowercase, its key, and its fields as
written but for the outer braces or quotes. -/
structure BibEntry where
  type : String
  key : String
  fields : Array (String × String)
  deriving Inhabited

/-- The value of the field `name` of the entry, when it has one. -/
def BibEntry.field? (e : BibEntry) (name : String) : Option String :=
  (e.fields.find? (·.1 == name)).map (·.2)

namespace Bib
open Std.Internal.Parsec String

/-- The text up to the `close` that ends a `{` or a `"` already read, outside nested braces. -/
partial def delimited (close : Char) (depth : Nat := 0) (acc : String := "") : Parser String := do
  let c ← any
  if c == close && depth == 0 then return acc
  delimited close (if c == '{' then depth + 1 else if c == '}' then depth - 1 else depth)
    (acc.push c)

/-- A field's value: braced, quoted or bare pieces, such as a number or `jan`, joined by `#`. -/
partial def value : Parser String := do
  let piece ← match ← peek? with
    | some '{' => skip *> delimited '}'
    | some '"' => skip *> delimited '"'
    | _ => many1Chars (satisfy Char.isAlphanum)
  ws
  if (← peek?) == some '#' then skip; ws; return piece ++ (← value) else return piece

/-- One `type{key, field = value, …}` after its `@`; `none` for a `@comment`, or for an `@` that no
entry type follows, which is text between entries. -/
def entry : Parser (Option BibEntry) := do
  let type := (← manyChars asciiLetter).toLower
  if type.isEmpty then return none
  ws; skipChar '{'
  if type == "comment" then discard <| delimited '}'; return none
  if type == "string" || type == "preamble" then fail s!"`@{type}` is not supported"
  let key ← ws *> many1Chars (satisfy fun c => !c.isWhitespace && !",{}".contains c)
  ws; skipChar ','
  let mut fields := #[]
  repeat
    ws
    if (← peek?) == some '}' then skip; break
    let name ← many1Chars (satisfy fun c => c.isAlphanum || "-_.:+".contains c)
    ws; skipChar '='; ws
    fields := fields.push (name.toLower, ← value)
    if (← peek?) == some ',' then skip
  return some { type, key, fields }

/-- Every entry of a BibTeX file. As in BibTeX, the text between entries is ignored. -/
def file : Parser (Array BibEntry) := do
  let mut entries := #[]
  repeat
    discard <| manyChars (satisfy (· != '@'))
    if (← peek?).isNone then break
    skip
    if let some e ← entry then
      if entries.any (·.key == e.key) then fail s!"the key `{e.key}` is given twice"
      entries := entries.push e
  return entries

end Bib

/-- The entries of the BibTeX file `path`. -/
def readBib (path : System.FilePath) : IO (Array BibEntry) := do
  let text ← IO.FS.readFile path
  match Bib.file ⟨text, text.startPos⟩ with
  | .success _ entries => return entries
  | .error ⟨s, pos⟩ err =>
    throw <| .userError s!"{path}:{((FileMap.ofString s).toPosition pos.offset).line}: {err}"

/-- `s` with each run of whitespace turned into one space, and none at the ends. -/
def squash (s : String) : String :=
  " ".intercalate ((s.splitToList Char.isWhitespace).filter (!·.isEmpty))

/-- Whether `l` is nonempty and made of digits. -/
def allDigits (l : List Char) : Bool := !l.isEmpty && l.all Char.isDigit

/-- `l` without a version suffix, a `v` followed by digits, when it has one. -/
def dropVersion (l : List Char) : List Char :=
  let digits := l.reverse.takeWhile Char.isDigit
  match l.reverse.drop digits.length with
  | 'v' :: rest => if digits.isEmpty then l else rest.reverse
  | _ => l

/-- The fields that identify an entry in a catalogue, each with a test of its value: a DOI, a
zbMATH number such as `0940.14012`, a MathSciNet number, and an arXiv identifier, `YYMM.NNNNN` or
`archive/YYMMNNN`, with or without a version. -/
def identifierFields : List (String × (List Char → Bool)) := [
  ("doi", fun l => l.take 3 == "10.".toList && allDigits ((l.drop 3).takeWhile (· != '/')) &&
    l.contains '/' && l.getLast? != some '/' && !l.any Char.isWhitespace),
  ("zbl", fun l => l.length == 10 && allDigits (l.take 4) && l[4]? == some '.' &&
    allDigits (l.drop 5)),
  ("mrnumber", allDigits),
  ("eprint", fun l =>
    let l := dropVersion l
    let number := (l.dropWhile (· != '/')).drop 1
    (allDigits (l.take 4) && l[4]? == some '.' && allDigits (l.drop 5) && l.length ≤ 10) ||
      (l.head?.any Char.isAlpha && number.length == 7 && allDigits number))]

/-- The identifiers of the entry, `(field, value)` for each of `identifierFields` that it has, or
an error naming one that is malformed. A DOI is given without a resolver address, a MathSciNet
number without `MR`, and an `eprint` counts when the entry has no `archiveprefix`, or `arXiv`. -/
def BibEntry.identifiers (e : BibEntry) : Except String (Array (String × String)) := do
  let arxiv := ((e.field? "archiveprefix").map (squash · |>.toLower)).all (· == "arxiv")
  let mut ids := #[]
  for (name, isValid) in identifierFields do
    let some v := (e.field? name).map squash | continue
    if name == "eprint" && !arxiv then continue
    let v := match name with
      | "doi" => (v.splitOn "doi.org/").getLast!
      | "mrnumber" => if v.startsWith "MR" then (v.drop 2).toString else v
      | _ => v
    unless isValid v.toList do throw s!"the field `{name}` of `{e.key}` is malformed: `{v}`"
    ids := ids.push (name, v)
  return ids

/-- The value of the identifier `name` of the entry, when it has a well-formed one. -/
def BibEntry.identifier? (e : BibEntry) (name : String) : Option String :=
  (e.identifiers.toOption.getD #[]).find? (·.1 == name) |>.map (·.2)

/-! ### CSL-JSON -/

/-- The member `key` of a JSON object, when there is a value for it. -/
def opt {α : Type} [ToJson α] (key : String) (value : Option α) : List (String × Json) :=
  (value.map fun v => (key, toJson v)).toList

/-- `s` without its braces, and with its whitespace squashed. -/
def unbrace (s : String) : String := squash ((s.replace "{" "").replace "}" "")

/-- The pieces of `s` between the characters satisfying `sep` outside braces. -/
def splitTop (s : String) (sep : Char → Bool) : List String :=
  let (parts, cur, _) := s.foldl (init := (#[], "", 0)) fun (parts, cur, depth) c =>
    if depth == 0 && sep c then (parts.push cur, "", depth)
    else (parts, cur.push c, if c == '{' then depth + 1 else if c == '}' then depth - 1 else depth)
  (parts.push cur).toList

/-- A CSL-JSON name: `family` and `given` from `Last, First` or `First Last`, else `literal`. -/
def cslName (words : List String) : Json :=
  let name := " ".intercalate words
  let person (family given : String) :=
    if (unbrace family).isEmpty || (unbrace given).isEmpty then json% { literal : $(unbrace name) }
    else json% { family : $(unbrace family), given : $(unbrace given) }
  match splitTop name (· == ','), words.dropLast, words.getLast? with
  | [family, given], _, _ => person family given
  | [_], given@(_ :: _), some family => person family (" ".intercalate given)
  | _, _, _ => json% { literal : $(unbrace name) }

/-- The CSL-JSON names of a BibTeX name list: names separated by ` and ` outside braces. -/
def cslNames (names : String) : Array Json :=
  let words := (splitTop (squash names) (· == ' ')).filter (!·.isEmpty)
  ((words.splitOn "and").filter (!·.isEmpty)).toArray.map cslName

/-- The CSL-JSON type of a BibTeX entry type. -/
def cslType : String → String
  | "article" => "article-journal"
  | "book" => "book"
  | "incollection" | "inbook" => "chapter"
  | "inproceedings" => "paper-conference"
  | "phdthesis" | "mastersthesis" => "thesis"
  | "techreport" => "report"
  | _ => "document"

/-- The CSL-JSON item of a BibTeX entry. Its fields are the BibTeX ones without their braces:
LaTeX in them is kept as it is written. `number` is the issue of a journal, the number of a book
in its series, and otherwise the number of the work itself. -/
def BibEntry.csl (e : BibEntry) : Json :=
  let text (csl bib : String) := opt csl ((e.field? bib).map unbrace)
  let number := if e.type == "article" then "issue"
    else if ["book", "incollection", "inbook", "inproceedings", "proceedings"].contains e.type
    then "collection-number" else "number"
  let year := (e.field? "year").map squash |>.filter (allDigits ·.toList)
  (json% { id : $(e.key), type : $(cslType e.type) }).mergeObj <| Json.mkObj <|
    text "title" "title" ++ opt "author" ((e.field? "author").map cslNames) ++
    opt "editor" ((e.field? "editor").map cslNames) ++
    text "container-title" (if (e.field? "journal").isSome then "journal" else "booktitle") ++
    text "collection-title" "series" ++ opt "volume" ((e.field? "volume").map squash) ++
    opt number ((e.field? "number").map squash) ++
    opt "page" ((e.field? "pages").map fun p => (squash p).replace "--" "–") ++
    text "edition" "edition" ++ text "publisher" "publisher" ++
    text "publisher-place" "address" ++ text "note" "note" ++
    opt "issued" (year.map fun y => json% { "date-parts" : [[$(y.toNat!)]] }) ++
    opt "DOI" (e.identifier? "doi") ++ opt "URL" ((e.field? "url").map squash)

/-- The address of a BibTeX entry, its `url` or else the address of one of its identifiers, and
the version of the work there, when the address is arXiv's and the identifier names one. -/
def BibEntry.address (e : BibEntry) : Option (String × Option String) :=
  let plain (uri : String) : String × Option String := (uri, none)
  ((e.field? "url").map (plain <| squash ·)).orElse fun _ =>
  ((e.identifier? "doi").map (plain s!"https://doi.org/{·}")).orElse fun _ =>
  ((e.identifier? "eprint").map fun id =>
    let bare := String.ofList (dropVersion id.toList)
    (s!"https://arxiv.org/abs/{bare}", some (id.drop bare.length).toString |>.filter (· != ""))
  ).orElse fun _ =>
  ((e.identifier? "zbl").map (plain s!"https://zbmath.org/?q=an:{·}")).orElse fun _ =>
  (e.identifier? "mrnumber").map (plain s!"https://mathscinet.ams.org/mathscinet-getitem?mr={·}")

/-- The identifiers of a BibTeX entry other than its DOI, which its CSL-JSON item has, under
their Literature Links keys; the arXiv identifier is without its version. -/
def BibEntry.otherIdentifiers (e : BibEntry) : Json :=
  Json.mkObj <| opt "arxiv" ((e.identifier? "eprint").map fun id =>
      String.ofList (dropVersion id.toList)) ++
    opt "zbl" (e.identifier? "zbl") ++ opt "mr" (e.identifier? "mrnumber")

/-! ### Roles -/

/-- A citation: a role `{cite "key"}[place]` in the docstring of the declaration `decl`, named as
Lean prints it, of the module `module`. -/
structure Role where
  decl : String
  module : String
  key : String
  place : String
  deriving BEq, Inhabited

open Doc in
/-- The text of an inline element of a docstring. -/
partial def inlineText : Inline ElabInline → String
  | .text s | .code s | .math _ s | .linebreak s => s
  | .emph xs | .bold xs | .concat xs | .link xs _ | .footnote _ xs | .other _ xs =>
    String.join (xs.map inlineText).toList
  | .image alt _ => alt

open Doc in
/-- The key and the text of each `{cite}` role in an inline element of a docstring. -/
partial def inlineCites : Inline ElabInline → Array (String × String)
  | .other (.custom v) xs =>
    let here := (v.get? Mathlib.VersoRoles.Citation).map fun cite =>
      (cite.key, String.join (xs.map inlineText).toList)
    here.toArray ++ xs.flatMap inlineCites
  | .emph xs | .bold xs | .concat xs | .link xs _ | .footnote _ xs | .other _ xs =>
    xs.flatMap inlineCites
  | _ => #[]

open Doc in
/-- The key and the text of each `{cite}` role in a block of a docstring. -/
partial def blockCites : Block ElabInline ElabBlock → Array (String × String)
  | .para xs => xs.flatMap inlineCites
  | .ul items | .ol _ items => items.flatMap (·.contents.flatMap blockCites)
  | .dl items => items.flatMap fun d => d.term.flatMap inlineCites ++ d.desc.flatMap blockCites
  | .blockquote bs | .concat bs | .other _ bs => bs.flatMap blockCites
  | _ => #[]

open Doc in
/-- The key and the text of each `{cite}` role in a section of a docstring. -/
partial def partCites (p : Part ElabInline ElabBlock Empty) : Array (String × String) :=
  p.title.flatMap inlineCites ++ p.content.flatMap blockCites ++ p.subParts.flatMap partCites

/-- The roles in the docstrings of the imported modules whose first name is one of `roots`, in
the order of the modules and of each docstring; one for each key and place of a declaration. -/
def roles (env : Environment) (roots : List Name) : Array Role := Id.run do
  let mut found := #[]
  for module in env.header.moduleNames, idx in [0:env.header.moduleNames.size] do
    unless roots.contains module.getRoot do continue
    for (decl, doc) in versoDocStringExt.getModuleEntries (level := .server) env idx do
      for (key, place) in doc.text.flatMap blockCites ++ doc.subsections.flatMap partCites do
        let role : Role :=
          ⟨(privateToUserName decl).toString, module.toString, key, squash place⟩
        unless found.contains role do found := found.push role
  return found

/-! ### Annotations -/

/-- The location of the place `place` of a work, under the profile of numbered items: its `label`
and, when the place ends with short pieces in parentheses after a number or a capital, as in
`Theorem 14 (a)` or `Theorem A (i), (ii)`, the `part` that narrows it. -/
def placeLocation (place : String) : Json :=
  let isPart (s : String) : Bool := (s.splitOn ", ").all fun piece =>
    match piece.toList with
    | '(' :: rest => rest.getLast? == some ')' && 2 ≤ rest.length && rest.length ≤ 5 &&
      rest.dropLast.all fun c => c.isAlphanum || c == '.' || c == '\''
    | _ => false
  let (label, part) := match place.splitOn " (" with
    | label :: rest@(_ :: _) =>
      let part := "(" ++ " (".intercalate rest
      let number := ((label.splitOn " ").getLast?.getD "").toList
      if isPart part && (number.any Char.isDigit ||
          (!number.isEmpty && number.all fun c => c.isUpper || c == '.')) then (label, some part)
      else (place, none)
    | _ => (place, none)
  (json% { profile : "https://leanmachinelearning.org/LMLExplore/literature/#numbered-item",
    label : $(label) }).mergeObj <| Json.mkObj <| opt "part" part

/-- The string at the path `path` of `j`, when there is one. -/
def str? (j : Json) (path : List String) : Option String :=
  (path.foldlM (fun (j : Json) key => (j.getObjVal? key).toOption) j).bind (·.getStr?.toOption)

/-- The ends of the side `side` of the annotation `a`: its `subject` or its `object`. -/
def ends (a : Json) (side : String) : Array Json :=
  ((a.getObjVal? side).bind (·.getArr?)).toOption.getD #[]

/-- Whether the Lean end `o` names the declaration of `r`, in its module if `o` gives one. -/
def Role.isAt (r : Role) (o : Json) : Bool :=
  str? o ["location", "declaration"] == some r.decl &&
    (str? o ["location", "module"]).all (· == r.module)

/-- The roles that the line `a` of the Literature Links file belongs to: one for each of its Lean
ends and each of its cited places. It is an error if one of them is not a role. -/
def rolesOf (bib : Array BibEntry) (roles : Array Role) (a : Json) :
    Except String (Array Role) := do
  let places := (ends a "subject").filterMap fun s =>
    (str? s ["citation", "id"]).bind fun key => (str? s ["title"]).map fun place => (key, place, s)
  let lean := (ends a "object").filterMap fun o =>
    (str? o ["location", "declaration"]).map fun decl => (decl, o)
  if places.isEmpty || lean.isEmpty then
    throw s!"the line {a.compress} needs a subject with `citation.id` and `title`, and an object \
      with `location.declaration`"
  let mut found := #[]
  for (decl, o) in lean do
    for (key, place, s) in places do
      let line := s!"the line for `{decl}`, `{key}`, `{place}`"
      let cited := roles.filter fun r => r.decl == decl && r.key == key
      let some r := cited.find? fun r => r.place == place && r.isAt o
        | throw s!"{line} belongs to no role: `{decl}` cites `{key}` at {if cited.isEmpty then
            "no place" else ", ".intercalate (cited.map fun r =>
              s!"`{r.place}` in `{r.module}`").toList}"
      let type := (bib.find? (·.key == key)).map (cslType ·.type)
      unless str? s ["citation", "type"] == type do
        throw s!"{line} gives the `citation.type` `{(str? s ["citation", "type"]).getD ""}`, and \
          the BibTeX entry is `{type.getD ""}`"
      found := found.push r
  return found

/-- The line `a` of the Literature Links file as it is exported, for the roles `roles` that it
belongs to: `citation` and `identifiers` from the BibTeX entries `bib`, the Lean ends with their
module at `commit` of `repo`, and the `id`. -/
def complete (bib : Array BibEntry) (roles : Array Role) (repo commit : String) (a : Json) : Json :=
  let subject := (ends a "subject").map fun s =>
    match (str? s ["citation", "id"]).bind fun key => bib.find? (·.key == key) with
    | none => s
    | some e =>
      let ids := ((s.getObjVal? "identifiers").toOption.getD (Json.mkObj [])).mergeObj
        e.otherIdentifiers
      (s.setObjVal! "citation" e.csl).mergeObj <| Json.mkObj <|
        if ids == Json.mkObj [] then [] else [("identifiers", ids)]
  let object := (ends a "object").map fun o =>
    match roles.find? (·.isAt o) with
    | none => o
    | some r => o.mergeObj <| json% { uri : $(repo), version : $(commit),
        location : $(((o.getObjVal? "location").toOption.getD (Json.mkObj [])).setObjVal! "module"
          r.module) }
  (Json.mkObj (opt "id" (roles[0]?.map fun r => s!"{r.key}:{r.place}"))).mergeObj <| a.mergeObj <|
    json% { subject : $(subject), object : $(object) }

/-- The annotation of the role `r` when the Literature Links file has no line for it, given the
entry `e` that it cites. -/
def bare (e : BibEntry) (r : Role) (repo commit : String) : Except String Json := do
  let some (uri, version) := e.address
    | throw s!"the entry `{r.key}` has no `url` and no identifier with an address"
  let subject := json% { type : $(if uri.toLower.endsWith ".pdf" then "pdf" else "html"),
    uri : $(uri), title : $(r.place), location : $(placeLocation r.place), citation : $(e.csl) }
  let ids := e.otherIdentifiers
  return json% { id : $(s!"{r.key}:{r.place}"),
    subject : [$(subject.mergeObj <| Json.mkObj <| opt "version" version ++
      if ids == Json.mkObj [] then [] else [("identifiers", ids)])],
    object : [{ type : "lean", uri : $(repo), version : $(commit),
      location : { declaration : $(r.decl), module : $(r.module) } }] }

/-- The annotations of the roles `roles`, one JSON line each, sorted by `id`, then by declaration:
the lines of the Literature Links file `links`, completed, and a bare annotation for each role
without a line. Every problem with the files `bibFile` and `links` is reported, and then nothing
is exported. -/
def annotations (roles : Array Role) (bibFile links : System.FilePath) (repo commit : String) :
    IO (Array String) := do
  let bib ← if roles.isEmpty then pure #[] else readBib bibFile
  let mut errors := #[]
  for key in (roles.map (·.key)).toList.eraseDups do
    let by_ := ", ".intercalate ((roles.filter (·.key == key)).map (s!"`{·.decl}`")).toList
    match (bib.find? (·.key == key)).map (·.identifiers) with
    | none => errors := errors.push s!"`{bibFile}` has no entry `{key}`, cited by {by_}"
    | some (.error msg) => errors := errors.push s!"{msg} (cited by {by_})"
    | some (.ok #[]) => errors := errors.push s!"the entry `{key}`, cited by {by_}, has no `doi`, \
        `zbl`, `mrnumber` or arXiv `eprint`, so nobody can look the work up in a catalogue"
    | some (.ok _) => pure ()
  let mut lines := #[]
  let mut joined := #[]
  if errors.isEmpty && (← links.pathExists) then
    for line in (← IO.FS.lines links).filter (!·.all Char.isWhitespace) do
      match (Json.parse line).bind (rolesOf bib roles) with
      | .error msg => errors := errors.push msg
      | .ok found =>
        if let some r := found.find? joined.contains then
          errors := errors.push s!"two lines for `{r.decl}`, `{r.key}`, `{r.place}`"
        joined := joined ++ found
        let annotation := complete bib found repo commit ((Json.parse line).toOption.getD .null)
        lines := lines.push ((str? annotation ["id"]).getD "", found[0]!.decl, annotation.compress)
  for r in roles do
    if !errors.isEmpty || joined.contains r then continue
    match bare (bib.find? (·.key == r.key)).get! r repo commit with
    | .ok annotation => lines := lines.push (s!"{r.key}:{r.place}", r.decl, annotation.compress)
    | .error msg => errors := errors.push msg
  unless errors.isEmpty do
    throw <| .userError <| "cannot export the citations: the `{cite}` roles do not agree with " ++
      s!"`{bibFile}` and `{links}`.{String.join (errors.toList.eraseDups.map ("\n  " ++ ·))}"
  -- a canonical order, by `id`, then declaration, keeps the published file stable
  let sorted := lines.qsort fun a b =>
    (compare a.1 b.1 |>.then (compare a.2.1 b.2.1) |>.then (compare a.2.2 b.2.2)).isLT
  return sorted.map (·.2.2)

def main (args : List String) : IO UInt32 := do
  let var (name default : String) : IO String :=
    return (← IO.getEnv name).filter (· != "") |>.getD default
  let commit ← var "CITATIONS_COMMIT" ""
  if commit.isEmpty then
    IO.eprintln "set `CITATIONS_COMMIT` to the commit that the Lean ends point to"
    return 1
  let repo ← var "CITATIONS_REPO" "https://github.com/leanprover-community/riemann-hypothesis"
  let out : System.FilePath := (← var "CITATIONS_OUT" "citations")
  let modules := if args.isEmpty then [`Main] else args.map String.toName
  try
    let env ← importModules (modules.toArray.map ({ module := · })) {}
    let found := roles env ([`Lib, `New, `Main, `Statements] ++ modules.map Name.getRoot)
    let lines ← annotations found "docs/references.bib" "docs/literature-links/citations.jsonl"
      repo commit
    IO.FS.createDirAll out
    IO.FS.writeFile (out / "citations.jsonl") (String.join (lines.toList.map (· ++ "\n")))
    IO.println s!"Wrote {lines.size} Literature Links annotations to {out / "citations.jsonl"}"
    return 0
  catch e =>
    IO.eprintln e
    return 1
