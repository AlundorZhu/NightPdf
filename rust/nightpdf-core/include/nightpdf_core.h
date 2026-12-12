// nightpdf_core.h — C ABI of rust/nightpdf-core (hayro 0.10.0). Hand-written; src/ffi.rs mirrors it.
//
// THREADING
//   npc_doc      thread-safe (Send + Sync). Every npc_doc_* function may run on any thread, concurrently.
//   npc_worker   single-thread: create, use and free it on ONE thread. Calls from another thread return
//                NPC_ERR_WRONG_THREAD (never UB, never a panic). Holds its own reference to the document.
//   npc_text     immutable after creation; every npc_text_* reader may run on any thread, concurrently.
//   npc_blob     owner of the arrays in npc_links / npc_outline; free once, any thread.
// OWNERSHIP
//   Pointers inside a result stay valid until that result's npc_*_free / npc_blob_free. Copy what you keep.
//   Pixel buffers belong to the caller. PDF bytes are borrowed zero-copy (see npc_doc_open).
// ERRORS
//   Functions returning int32_t return NPC_OK (0) or a negative NPC_ERR_*. Every export runs inside
//   catch_unwind; a Rust panic returns NPC_ERR_PANIC and leaves the document usable.
// COORDINATES
//   "user space"    = PDF page space: unrotated, y up, absolute (not crop-relative) — same as PDFKit's PDFPage.
//   "display space" = points, origin top-left of the (intersected) crop box, y down, /Rotate applied.
//   display = transform * user, transform = hayro page.initial_transform(invert_y = true).
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define NPC_ABI_VERSION 1

#define NPC_OK                0
#define NPC_ERR_ARGUMENT     (-1)   // null pointer, bad length, size over the limits, non-finite scale
#define NPC_ERR_INVALID_PDF  (-2)   // unreadable; also InvalidEncryption / UnsupportedAlgorithm
#define NPC_ERR_PASSWORD     (-3)   // needs a user password (owner-only files open without one)
#define NPC_ERR_NO_PAGES     (-4)
#define NPC_ERR_PAGE_RANGE   (-5)
#define NPC_ERR_WRONG_THREAD (-6)
#define NPC_ERR_NOT_FOUND    (-7)   // npc_text_hit without NPC_HIT_NEAREST and nothing under the point
#define NPC_ERR_PANIC       (-99)

typedef struct npc_doc npc_doc;
typedef struct npc_worker npc_worker;
typedef struct npc_text npc_text;
typedef struct npc_blob npc_blob;

typedef void (*npc_release_fn)(void *_Nullable owner);
// level: 0 debug, 1 info, 2 error. utf8 is not NUL-terminated; valid only during the call. Any thread.
typedef void (*npc_log_fn)(int32_t level, const char *_Nonnull utf8, size_t len);

uint32_t npc_abi_version(void);                         // == NPC_ABI_VERSION
void npc_set_log(npc_log_fn _Nullable fn);              // once at launch; also installs the panic hook
void npc_blob_free(npc_blob *_Nullable blob);

// ---------------------------------------------------------------- documents (any thread)
// Borrows bytes[0..len) without copying. Rust calls release(owner) exactly once, on any thread, when the
// last reference to the bytes goes (after npc_doc_free and every worker of the doc are gone). On failure
// release(owner) is called before returning NULL and *err is set. The owner wrapper is built as the very
// first step, so this also holds for len == 0 and for a caught panic; Swift never releases owner itself.
// Swift does not call this with empty data (it throws .invalid first). Tries the empty password only.
npc_doc *_Nullable npc_doc_open(const uint8_t *_Nonnull bytes, size_t len,
                                void *_Nullable owner, npc_release_fn _Nullable release,
                                int32_t *_Nonnull err);
void npc_doc_free(npc_doc *_Nullable doc);              // drops the caller's reference
uint32_t npc_doc_page_count(const npc_doc *_Nonnull doc);

#define NPC_DOC_ENCRYPTED 1u
#define NPC_DOC_NO_COPY   2u                             // /P bit 5 clear
#define NPC_DOC_NO_PRINT  4u                             // /P bit 3 clear
uint32_t npc_doc_flags(const npc_doc *_Nonnull doc);

typedef struct {
    double crop_x0, crop_y0, crop_x1, crop_y1;  // intersected crop box (crop ∩ media), user space
    double width, height;                       // display size in points (w/h swapped for 90/270)
    double transform[6];                        // a b c d e f: user -> display (initial_transform(true))
    int32_t rotation;                           // 0, 90, 180, 270
    uint32_t reserved;
} npc_page_info;                                // 104 bytes
// Fills out[0..count) for pages first..first+count. Computed at open (µs for 1,500 pages), so a memcpy.
int32_t npc_doc_page_infos(const npc_doc *_Nonnull doc, uint32_t first, uint32_t count,
                           npc_page_info *_Nonnull out);

// Re-parses the PDF from the same bytes (drops decoded page content) and bumps an internal generation;
// workers rebuild their caches on their next call. Safe while other threads render.
void npc_doc_trim(npc_doc *_Nonnull doc);

// ---------------------------------------------------------------- destinations and actions
enum { NPC_FIT_XYZ = 0, NPC_FIT_FIT, NPC_FIT_H, NPC_FIT_V, NPC_FIT_R, NPC_FIT_B, NPC_FIT_BH, NPC_FIT_BV };
#define NPC_DEST_HAS_LEFT 1u
#define NPC_DEST_HAS_TOP  2u
typedef struct {
    int32_t page;          // page index; -1 = unresolved
    uint8_t fit;           // NPC_FIT_*
    uint8_t flags;         // NPC_DEST_HAS_*
    uint16_t reserved;
    float left, top;       // user space; valid when the flag is set (mapping: D12)
} npc_dest;                // 16 bytes

enum { NPC_ACTION_NONE = 0, NPC_ACTION_GOTO, NPC_ACTION_URI, NPC_ACTION_NAMED, NPC_ACTION_OTHER };
enum { NPC_NAMED_NEXT = 1, NPC_NAMED_PREV, NPC_NAMED_FIRST, NPC_NAMED_LAST };
typedef struct {
    uint8_t kind;          // NPC_ACTION_*; GoToR, Launch, JavaScript, unresolved GoTo -> OTHER
    uint8_t named;         // NPC_NAMED_* when kind == NAMED
    uint16_t reserved;
    npc_dest dest;         // when kind == GOTO
    uint32_t str_off, str_len;   // URI (UTF-8) in the result's string table when kind == URI
} npc_action;              // 28 bytes

typedef struct { float x0, y0, x1, y1; } npc_rect;                     // user space, x0<=x1, y0<=y1
typedef struct { float x0, y0, x1, y1, x2, y2, x3, y3; } npc_quad;    // bl, br, tr, tl; user space

// ---------------------------------------------------------------- links (any thread; shallow, no content interpretation)
typedef struct {
    npc_rect rect;                   // normalised /Rect
    uint32_t quad_first, quad_count; // /QuadPoints as quads (0 = use rect)
    npc_action action;
} npc_link;                          // 52 bytes
typedef struct {
    const npc_link *_Nullable links; uint32_t count;
    const npc_quad *_Nullable quads; uint32_t quad_count;
    const uint8_t *_Nullable strings; uint32_t strings_len;
    npc_blob *_Nullable blob;        // free with npc_blob_free (NULL when count == 0)
} npc_links;
int32_t npc_doc_links(const npc_doc *_Nonnull doc, uint32_t page, npc_links *_Nonnull out);

// ---------------------------------------------------------------- outline (any thread; shallow)
typedef struct {
    uint32_t depth;                 // 0 = top level; items are in pre-order
    uint32_t title_off, title_len;  // decoded UTF-8 in the string table
    uint8_t has_title;              // 0 when /Title is missing -> "Untitled" in Swift
    uint8_t is_open;                // /Count > 0 (unused by the UI)
    uint16_t reserved;
    npc_action action;              // /Dest is reported as GOTO; /A GoTo resolved (named dests too)
} npc_outline_item;                 // 44 bytes
typedef struct {
    const npc_outline_item *_Nullable items; uint32_t count;
    const uint8_t *_Nullable strings; uint32_t strings_len;
    npc_blob *_Nullable blob;
} npc_outline;
int32_t npc_doc_outline(const npc_doc *_Nonnull doc, npc_outline *_Nonnull out);

// ---------------------------------------------------------------- workers (one thread each)
npc_worker *_Nullable npc_worker_new(npc_doc *_Nonnull doc, int32_t *_Nonnull err);   // on the thread that will use it
void npc_worker_free(npc_worker *_Nullable worker);     // on its own thread
// Drops the worker's cell (caches AND its Arc of the current Pdf) now; the next call rebuilds it from the
// document's current parse. Call after npc_doc_trim, never before it.
void npc_worker_trim(npc_worker *_Nonnull worker);

// ---------------------------------------------------------------- rendering (worker thread)
#define NPC_RENDER_NIGHT          1u   // night post-process (ink 230/255) over the whole buffer
#define NPC_RENDER_NO_ANNOTATIONS 2u   // page content only
#define NPC_RENDER_EMBOLDEN       4u   // thicken filled text to match macOS font smoothing (the Mac sets it)
typedef struct {
    uint32_t page;
    uint32_t flags;          // NPC_RENDER_*
    double scale;            // device pixels per display point; finite, 0 < scale <= 64
    double origin_x;         // tile's top-left, in device px of the page laid out at `scale`
    double origin_y;         //   (display space × scale; may be fractional)
    uint32_t width, height;  // 1…8192 each, width*height <= 64 Mi
} npc_tile;                  // 40 bytes
// out: exactly width*height*4 bytes (out_len >= that), RGBA8 premultiplied, row = width*4, top row first,
// fully opaque. The buffer is cleared white, the page area rendered (annotation /AP included unless
// NO_ANNOTATIONS, P9 fallbacks included), then NIGHT applied to every pixel. On error the buffer is white
// (or paper 25 with NIGHT) and the code says why.
int32_t npc_render(npc_worker *_Nonnull worker, const npc_tile *_Nonnull tile,
                   uint8_t *_Nonnull out, size_t out_len);

// ---------------------------------------------------------------- text (extract on a worker; read anywhere)
#define NPC_ITEM_SYNTHETIC 1u     // space inserted between words
#define NPC_ITEM_NEWLINE   2u     // "\n" between lines; zero-size quad at the end of the previous line
#define NPC_ITEM_INVISIBLE 4u     // Tr 3 / Tr 7 text (OCR layers)
typedef struct {
    uint32_t utf16_start;         // offset in the page string
    uint16_t utf16_len;           // 1 or 2 (0 never)
    uint16_t flags;               // NPC_ITEM_*
    uint32_t line;                // line index, reading order
    npc_quad quad;                // user space
} npc_text_item;                  // 44 bytes
typedef struct {
    uint32_t item_first, item_count;
    npc_rect bounds;              // union of the line's item quads, user space
} npc_text_line;                  // 24 bytes

npc_text *_Nullable npc_text_extract(npc_worker *_Nonnull worker, uint32_t page, int32_t *_Nonnull err);
void npc_text_free(npc_text *_Nullable text);   // any thread, once, after the last reader returned
// Functions below that return void or a count: on a caught panic they write start = end = offset
// (npc_text_word / _line_range) or return 0 (npc_text_rects), so callers never read garbage.
const uint16_t *_Nullable npc_text_utf16(const npc_text *_Nonnull text, uint32_t *_Nonnull len);
const npc_text_item *_Nullable npc_text_items(const npc_text *_Nonnull text, uint32_t *_Nonnull count);
const npc_text_line *_Nullable npc_text_lines(const npc_text *_Nonnull text, uint32_t *_Nonnull count);

#define NPC_HIT_NEAREST 1u
// User-space point -> caret offset in [0, utf16_len]: the item under the point (or, with NEAREST, the
// nearest by line-centre distance then horizontal distance), before/after it by its mid-point.
int32_t npc_text_hit(const npc_text *_Nonnull text, float x, float y, uint32_t flags,
                     uint32_t *_Nonnull offset);
// Word / line containing offset, as [start, end) UTF-16 offsets.
void npc_text_word(const npc_text *_Nonnull text, uint32_t offset,
                   uint32_t *_Nonnull start, uint32_t *_Nonnull end);
void npc_text_line_range(const npc_text *_Nonnull text, uint32_t offset,
                         uint32_t *_Nonnull start, uint32_t *_Nonnull end);
// One quad per line touched by [start, end) (newline items skipped). Writes min(n, cap) quads to out
// (out may be NULL when cap == 0) and returns n.
uint32_t npc_text_rects(const npc_text *_Nonnull text, uint32_t start, uint32_t end,
                        npc_quad *_Nullable out, uint32_t cap);
