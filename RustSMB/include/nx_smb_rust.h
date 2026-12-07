#ifndef NX_SMB_RUST_H
#define NX_SMB_RUST_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NxSmbClient NxSmbClient;

typedef void (*nx_smb_trace_cb)(const char *message, void *user_ctx);
typedef bool (*nx_smb_progress_cb)(int64_t bytes, int64_t total, void *user_ctx);

/// Returns a static NUL-terminated engine version string (e.g. "smb2 0.43.4").
const char *nx_smb_version(void);

/// Creates a new SMB client handle (does not connect until list_shares or connect_share is called).
/// Returns NULL on invalid arguments and writes a message to err_buf.
NxSmbClient *nx_smb_client_new(const char *host,
                               const char *user,
                               const char *password,
                               char *err_buf,
                               size_t err_len);

/// Frees a client handle created by nx_smb_client_new. Safe to call with NULL.
void nx_smb_client_free(NxSmbClient *client);

/// Frees a heap-allocated NUL-terminated string returned via out_json parameters. Safe with NULL.
void nx_smb_free_string(char *ptr);

/// Connects the session and mounts the named share. Returns 0 on success or POSIX errno.
int32_t nx_smb_connect_share(NxSmbClient *client,
                             const char *share,
                             char *err_buf,
                             size_t err_len);

/// Unmounts the current share and closes the session. Returns 0 on success or POSIX errno.
int32_t nx_smb_disconnect_share(NxSmbClient *client);

/// Lists shares on the server. On success, *out_json holds a JSON array of share name strings
/// that the caller must free with nx_smb_free_string().
int32_t nx_smb_list_shares(NxSmbClient *client,
                           char **out_json,
                           char *err_buf,
                           size_t err_len);

/// Lists a directory inside the connected share. On success, *out_json holds a JSON array of
/// objects {"name":..., "is_dir":bool, "size":int64, "mtime":double|null}.
int32_t nx_smb_list_dir(NxSmbClient *client,
                        const char *path,
                        char **out_json,
                        char *err_buf,
                        size_t err_len);

/// Queries file size in bytes. Returns 0 on success (writing *out_size) or POSIX errno.
int32_t nx_smb_file_size(NxSmbClient *client,
                         const char *path,
                         int64_t *out_size,
                         char *err_buf,
                         size_t err_len);

/// Creates a directory at path inside the connected share.
int32_t nx_smb_create_dir(NxSmbClient *client,
                          const char *path,
                          char *err_buf,
                          size_t err_len);

/// Renames or moves an item without overwriting an existing different destination.
int32_t nx_smb_move_item(NxSmbClient *client,
                         const char *source,
                         const char *destination,
                         char *err_buf,
                         size_t err_len);

/// Deletes a file or recursively deletes a directory (removing reparse links without traversing them).
int32_t nx_smb_remove_item(NxSmbClient *client,
                           const char *path,
                           char *err_buf,
                           size_t err_len);

/// Streams a remote file to local_path using pipelined reads.
/// When max_read_size > 0, caps each SMB READ chunk to min(max_read_size, negotiated).
/// Removes partial local_path on error or cancellation (returning ECANCELED).
int32_t nx_smb_download_file(NxSmbClient *client,
                             const char *remote_path,
                             const char *local_path,
                             int32_t max_read_size,
                             nx_smb_trace_cb trace_cb,
                             nx_smb_progress_cb progress_cb,
                             void *user_ctx,
                             char *err_buf,
                             size_t err_len);

/// Streams local_path to remote_path using pipelined writes with auto-flush on completion.
/// Calls FileWriter::abort on cancellation (returning ECANCELED).
int32_t nx_smb_upload_file(NxSmbClient *client,
                           const char *local_path,
                           const char *remote_path,
                           nx_smb_trace_cb trace_cb,
                           nx_smb_progress_cb progress_cb,
                           void *user_ctx,
                           char *err_buf,
                           size_t err_len);

#ifdef __cplusplus
}
#endif

#endif // NX_SMB_RUST_H
