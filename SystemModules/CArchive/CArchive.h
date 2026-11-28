// The macOS SDK ships libarchive and its linker stub, but omits the headers.
// Declare the public read-only ZIP interfaces used by IPAArchive.
#pragma once
#include <stdint.h>
#include <sys/types.h>
#include <stddef.h>

struct archive;
struct archive_entry;
enum { ARCHIVE_OK = 0, ARCHIVE_EOF = 1 };

struct archive *archive_read_new(void);
int archive_read_support_format_zip_seekable(struct archive *);
int archive_read_open_fd(struct archive *, int, size_t);
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_free(struct archive *);
const char *archive_error_string(struct archive *);
const char *archive_entry_pathname_utf8(struct archive_entry *);
const char *archive_entry_hardlink(struct archive_entry *);
const char *archive_entry_symlink(struct archive_entry *);
mode_t archive_entry_mode(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
