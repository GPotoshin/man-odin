package man

import "base:runtime"
import "core:os"
import "core:io"
import "core:strings"
import "core:fmt"
import "core:unicode/utf8"
import s "core:text/scanner"

COMMENT_LITS :: " /*\n"
MAX_JOINED_LEN :: 80 // longer multiline declarations keep their lines

Header_Data :: struct {
  title: string,
  date: string,
  collection: string,
  version: string,
}

write_header :: proc(w: io.Writer, data: Header_Data) -> io.Error {
  _ = io.write_string(w, ".TH ") or_return
  _ = io.write_string(w, data.title) or_return
  _ = io.write_string(w, " 3 \"") or_return
  _ = io.write_string(w, data.date) or_return
  _ = io.write_string(w, "\" \"") or_return
  _ = io.write_string(w, data.version) or_return
  _ = io.write_string(w, "\" \"") or_return 
  _ = io.write_string(w, data.collection) or_return
  _ = io.write_string(w, "\"\n\n.SH NAME\n") or_return
  return nil
}

read_parse_and_write_description_and_declarations :: proc(w: io.Writer, file: $F, import_path: string) {
  when F != ^os.File && F != string {
    #panic("`read_parse_and_write_description_and_declarations` only supports `string` or `os.Handle` for `file` parameter")
  }
  scratch := runtime.default_temp_allocator_temp_begin()
  defer runtime.default_temp_allocator_temp_end(scratch)
  data, ferr := os.read_entire_file(file, context.temp_allocator)
  if ferr != nil {
    fmt.println("failed to read file:", ferr)
    return
  }

  s: Scanner
  file_name: string
  when F == ^os.File {
    file_name = os.name(file)
  } else {
    file_name = file
  }
  init_scanner(&s, data, file_name)
  parse_and_write_package_description(w, &s, import_path)
  parse_and_write_declarations(w, &s)
}

read_parse_and_write_declarations_from_path :: proc(w: io.Writer, path: string) {
  scratch := runtime.default_temp_allocator_temp_begin()
  defer runtime.default_temp_allocator_temp_end(scratch)
  data, ferr := os.read_entire_file(path, context.temp_allocator)
  if ferr != nil {
    fmt.println("failed to read file:", path, "error:", ferr)
    return
  }

  s: Scanner
  init_scanner(&s, data, path)
  parse_and_write_declarations(w, &s)
}

Scanner :: s.Scanner

init_scanner :: proc(h: ^Scanner, data: []byte, filename: string) {
  s.init(h, string(data), filename)
  h.flags = s.Odin_Like_Tokens - {.Skip_Comments}
}

Parse_Flag :: enum u32 {
  Scanning_Body,
  Writting_Comm,
}
Parse_Flags :: distinct bit_set[Parse_Flag; u32]

parse_and_write_package_description :: proc(w: io.Writer, h: ^s.Scanner, import_path: string) {
  werr: io.Error
  package_comment: string
  package_name: string

  {
    tok := s.scan(h)
    if tok == s.Comment {
      text := s.token_text(h)
      package_comment = strings.trim(text, COMMENT_LITS)
      if end := strings.index_byte(package_comment, '\n'); end != -1 {
        package_comment = package_comment[:end]
      }
    }
    // skipping other comments and file tags
    for tok != s.EOF && s.token_text(h) != "package" do tok = s.scan(h)
    if s.token_text(h) == "package" {
      tok = s.scan(h)
      package_name = s.token_text(h)
    }
  }

  if package_comment != "" && package_name != "" {
      if _, werr = io.write_string(w, "odin "); werr != nil do return
      if _, werr = io.write_string(w, package_name); werr != nil do return
      if _, werr = io.write_string(w, " \\- "); werr != nil do return
      if _, werr = write_without(w, package_comment, "`"); werr != nil do return
  }

  if package_name != "" {
    if _, werr = io.write_string(w, "\n\n.SH SYNOPSIS\n.B import \\&\""); werr != nil do return
    if _, werr = io.write_string(w, import_path if import_path != "" else package_name); werr != nil do return
  }
  if _, werr = io.write_string(w, "\"\n\n.SH DECLARATIONS\n\n"); werr != nil do return
}

parse_and_write_declarations :: proc(w: io.Writer, h: ^s.Scanner) {
  werr: io.Error

  { // looking for `#+private` on a copy, so that no token is lost
    tags := h^
    for tok := s.scan(&tags); tok != s.EOF && s.token_text(&tags) != "package"; tok = s.scan(&tags) {
      if tok != '#' || s.peek(&tags) != '+' do continue
      s.scan(&tags)
      s.scan(&tags)
      if s.token_text(&tags) == "private" do return
    }
  }

  Token :: struct {
    tok: rune,
    text: string,
    pos: int,
    end: int,
  }

  rb_len :: 8
  Ring_Buffer :: struct {
    data: [rb_len]Token,
    head: uint,
  }

  rb_push :: proc "contextless" (b: ^Ring_Buffer, t: Token) {
    b.data[b.head & (rb_len-1)] = t
    b.head += 1
  }

  rb_peek :: proc "contextless" (b: ^Ring_Buffer, offset: int) -> Token {
    return b.data[uint(int(b.head)+offset) & (rb_len-1)]
  }

  rb_token_is :: proc "contextless" (b: ^Ring_Buffer, offset: int, r: rune) -> bool {
    old_t := rb_peek(b, offset)
    return old_t.tok == r 
  }
  rb_text_is ::  proc "contextless" (b: ^Ring_Buffer, offset: int, str: string) -> bool {
    old_t := rb_peek(b, offset)
    return old_t.text == str 
  }

  rb: Ring_Buffer
  t: Token

  Decl_Kind :: enum {
    Regular,
    Proc,
    Struct,
    Enum,
    Union,
  }
  decl_kind: Decl_Kind
  comment: string
  beg_decl: int
  flags: Parse_Flags

  parsing_stage := 0
  scope_level := 0
  paren_level := 0

  // START :: 0
  // END :: START + 5
  i := 0
  for {
    t.tok = s.scan(h)
    t.text = s.token_text(h)
    t.pos = h.tok_pos
    t.end = h.tok_end
    if t.tok == s.EOF do break
    // if i >= START && i < END do fmt.println(i, ":", t.text)

    // theoretically we should not get it in strings, but we need still to check
    // that and also in chars
    switch t.tok {
    case '{': scope_level += 1
    case '}': scope_level -= 1
    case '(': paren_level += 1
    case ')': paren_level = max(paren_level-1, 0) // sources may have a stray one
    }

    SEARCHING_DECL ::  0
    SCANNING_KEYW  ::  1
    CHECKING_BODY  ::  2
    SCANNING_DECL  ::  3
    switch parsing_stage {
    case SEARCHING_DECL:
      // if i >= START && i < END do fmt.println("SEARCHING_DECL")
      // matches constants `a ::` as well as variables `a: T` and `a :=`
      if t.tok == ':' && rb_token_is(&rb, -1, s.Ident) && scope_level == 0 && paren_level == 0 {
        if (rb_token_is(&rb, -3, '@') && rb_text_is(&rb, -2, "private")) ||
           (rb_token_is(&rb, -5, '@') && rb_text_is(&rb, -3, "private")) ||
           (rb_token_is(&rb, -7, '@') && rb_text_is(&rb, -5, "private")) { // e.g. @(private="file")
          break
        }

        old_t := rb_peek(&rb, -1)
        beg_decl = old_t.pos

        if old_t := rb_peek(&rb, -2); old_t.tok == s.Comment {
          comment = old_t.text
          flags |= {.Writting_Comm}
        }
        parsing_stage = SCANNING_KEYW
      }
    case SCANNING_KEYW:
      // if i >= START && i < END do fmt.println("SCANNING_KEYW")
      if t.tok == ':' do break // second colon of `::`
      switch t.text {
        case "proc": decl_kind = .Proc
        case "struct": decl_kind = .Struct
        case "enum": decl_kind = .Enum
        case "union": decl_kind = .Union
        case: decl_kind = .Regular
      }
      if decl_kind != .Regular {
        parsing_stage = CHECKING_BODY
      } else {
        if is_line_end(h.src, t.end) {
          werr = write_decl(w, string(h.src[beg_decl:t.end]), comment, flags)
          if werr != nil do return
          flags = {}
          parsing_stage = SEARCHING_DECL
          continue
        }
        parsing_stage = SCANNING_DECL
      }
    case CHECKING_BODY:
      // if i >= START && i < END do fmt.println("CHECKING_BODY")
      if t.tok == '{' || decl_kind == .Enum || decl_kind == .Union {
        flags |= {.Scanning_Body}
      }
      parsing_stage = SCANNING_DECL

    case SCANNING_DECL:
      // if i >= START && i < END do fmt.println("SCANNING_DECL")
      decl_str: string

      if .Scanning_Body in flags {
        if t.tok == '}' && scope_level == 0 { 
          // if i >= START && i < END do fmt.println("scanning body")
          decl_str = string(h.src[beg_decl:t.pos+1])
          if old_t := rb_peek(&rb, -1); old_t.tok == ',' {
            raw_data(h.src)[old_t.pos] = ' '
          }
        }
      } else {
        if paren_level == 0 && is_line_end(h.src, t.end) {
          // if i >= START && i < END do fmt.println("scanning til end of line")
          if t.tok == '{' {
            decl_str = string(h.src[beg_decl:t.pos])
          } else {
            decl_str = string(h.src[beg_decl:t.end])
          }
        }
      }

      if len(decl_str) != 0 {
        // if i >= START && i < END do fmt.println("writing declaration")
        werr = write_decl(w, decl_str, comment, flags)
        if werr != nil do return
        flags = {}
        parsing_stage = SEARCHING_DECL
      }
    }

    rb_push(&rb, t)
    i += 1
  }
}

write_decl :: proc(w: io.Writer, decl_str: string, comment: string, flags: Parse_Flags) -> io.Error {
  // joining lines would break `//` comments and make long declarations unreadable
  multiline := strings.contains_rune(decl_str, '\n') &&
               (len(decl_str) > MAX_JOINED_LEN || strings.contains(decl_str, "//"))
  if multiline {
    _ = io.write_string(w, ".nf\n\\fB\\&") or_return
    write_roff(w, decl_str, true) or_return
    _ = io.write_string(w, "\\fR\n.fi") or_return
  } else {
    _ = io.write_string(w, ".B \\&") or_return
    write_roff(w, decl_str) or_return
  }
  if .Writting_Comm in flags {
    trimmed := strings.trim(comment, COMMENT_LITS)
    c_end := strings.index_byte(trimmed, '\n')

    _ = io.write_string(w, "\n.sp -1\n.IP\n\\&") or_return
    if c_end != -1 {
      write_roff(w, trimmed[:c_end]) or_return
    } else {
      write_roff(w, trimmed) or_return
    }
    _ = io.write_string(w, "\n.PP\n") or_return
  } else {
     _ = io.write_string(w, "\n\n") or_return
  }
  return nil
}

@private
is_line_end :: proc(src: string, pos: int) -> bool {
  rest := strings.trim_left(src[pos:], " \t\r")
  return len(rest) > 0 && rest[0] == '\n'
}

@private
write_roff :: proc(w: io.Writer, s: string, keep_lines := false) -> io.Error {
  start := 0
  for i := 0; i < len(s); i += 1 {
    escaped: string
    switch s[i] {
    case '\\': escaped = "\\e"
    case '"':  escaped = "\\(dq"
    case '\t': escaped = "    " if keep_lines else " "
    case '\n': escaped = "\n\\&" if keep_lines else " "
    case: continue
    }
    _ = io.write_string(w, s[start:i]) or_return
    _ = io.write_string(w, escaped) or_return
    start = i+1
  }
  _ = io.write_string(w, s[start:]) or_return
  return nil
}

@private
write_without :: proc(w: io.Writer, s: string, skip: string) -> (n: int, err: io.Error) {
  start: int
  for r, end in s {
    if strings.contains_rune(skip, r) {
      if start < end {
        n += io.write_string(w, s[start:end]) or_return
      }
      start = end+utf8.rune_size(r)
    }
  }
  if start < len(s) {
    n += io.write_string(w, s[start:]) or_return
  }
  return
}

to_upper_char :: proc "contextless" (c: ^u8) {
  if 'a' <= c^ && c^ <= 'z' {
    c^ -= 'a'-'A'
  }
}

to_upper :: proc "contextless" (s: []u8) {
  for i := 0; i < len(s); i += 1 {
    to_upper_char(&s[i])
  }
}

odin_collection_string :: proc(name: string, allocator := context.allocator) -> string {
  scratch := runtime.default_temp_allocator_temp_begin()
  defer runtime.default_temp_allocator_temp_end(scratch)
  name_copy := strings.clone(name, context.temp_allocator)
  to_upper_char(raw_data(name_copy))
  return strings.concatenate({"Odin Collection ", name_copy}, allocator)
}
