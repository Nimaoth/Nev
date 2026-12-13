/* Minimal libgit2 wrapper for Nev's local (browser) version control backend. */
#include <git2.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef void (*nev_status_cb)(void *ctx, const char *path, const char *old_path, char staged, char unstaged);
typedef void (*nev_log_cb)(void *ctx, const char *id, const char *summary, const char *date, const char *author);
typedef void (*nev_hunk_cb)(void *ctx, int old_start, int old_lines, int new_start, int new_lines);
typedef void (*nev_line_cb)(void *ctx, const char *content, size_t length);

static int initialized;

static int nev_init(void)
{
    if (!initialized) {
        if (git_libgit2_init() < 0)
            return -1;
        /* Browser files are owned by a synthetic user. */
        git_libgit2_opts(GIT_OPT_SET_OWNER_VALIDATION, 0);
        initialized = 1;
    }
    return 0;
}

git_repository *nev_git_open(const char *path)
{
    git_repository *repo = NULL;
    if (nev_init() < 0 || git_repository_open(&repo, path) < 0)
        return NULL;
    return repo;
}

void nev_git_close(git_repository *repo)
{
    git_repository_free(repo);
}

void nev_git_free(void *data)
{
    free(data);
}

/* Returns 0 on success; ahead/behind are -1 without an upstream. */
int nev_git_branch(git_repository *repo, char *name, size_t name_size, int *ahead, int *behind)
{
    git_reference *head = NULL, *upstream = NULL;
    const git_oid *local, *remote;
    size_t a, b;
    int result = git_repository_head(&head, repo);

    *ahead = *behind = -1;
    if (result == GIT_EUNBORNBRANCH || result == GIT_ENOTFOUND) {
        git_reference *symbolic = NULL;
        if (git_reference_lookup(&symbolic, repo, "HEAD") < 0)
            return -1;
        snprintf(name, name_size, "%s", git_reference_symbolic_target(symbolic) ?
            git_reference_symbolic_target(symbolic) + (strncmp(git_reference_symbolic_target(symbolic), "refs/heads/", 11) == 0 ? 11 : 0) : "HEAD");
        git_reference_free(symbolic);
        return 0;
    }
    if (result < 0)
        return -1;

    snprintf(name, name_size, "%s", git_repository_head_detached(repo) ? "HEAD" : git_reference_shorthand(head));
    if (git_branch_upstream(&upstream, head) == 0) {
        local = git_reference_target(head);
        remote = git_reference_target(upstream);
        if (local && remote && git_graph_ahead_behind(&a, &b, repo, local, remote) == 0) {
            *ahead = (int)a;
            *behind = (int)b;
        }
    }
    git_reference_free(upstream);
    git_reference_free(head);
    return 0;
}

static char staged_status(unsigned flags)
{
    if (flags & GIT_STATUS_INDEX_NEW) return 'A';
    if (flags & GIT_STATUS_INDEX_RENAMED) return 'R';
    if (flags & GIT_STATUS_INDEX_DELETED) return 'D';
    if (flags & (GIT_STATUS_INDEX_MODIFIED | GIT_STATUS_INDEX_TYPECHANGE)) return 'M';
    return '.';
}

static char unstaged_status(unsigned flags)
{
    if (flags & GIT_STATUS_CONFLICTED) return 'U';
    if (flags & GIT_STATUS_WT_NEW) return '?';
    if (flags & GIT_STATUS_WT_RENAMED) return 'R';
    if (flags & GIT_STATUS_WT_DELETED) return 'D';
    if (flags & (GIT_STATUS_WT_MODIFIED | GIT_STATUS_WT_TYPECHANGE)) return 'M';
    return '.';
}

int nev_git_status(git_repository *repo, nev_status_cb callback, void *ctx)
{
    git_status_options options = GIT_STATUS_OPTIONS_INIT;
    git_status_list *list = NULL;
    size_t i, count;

    options.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR;
    options.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS |
        GIT_STATUS_OPT_RENAMES_HEAD_TO_INDEX;
    if (git_status_list_new(&list, repo, &options) < 0)
        return -1;

    count = git_status_list_entrycount(list);
    for (i = 0; i < count; i++) {
        const git_status_entry *entry = git_status_byindex(list, i);
        char staged = staged_status(entry->status), unstaged = unstaged_status(entry->status);

        if (staged != '.' && entry->head_to_index) {
            const git_diff_delta *delta = entry->head_to_index;
            callback(ctx, delta->new_file.path,
                staged == 'R' ? delta->old_file.path : "", staged, '.');
        }
        if (unstaged != '.') {
            const git_diff_delta *delta = entry->index_to_workdir;
            const char *path = delta ? delta->new_file.path : entry->head_to_index->new_file.path;
            callback(ctx, path, "", '.', unstaged);
        }
    }
    git_status_list_free(list);
    return 0;
}

int nev_git_log(git_repository *repo, int max_count, nev_log_cb callback, void *ctx)
{
    git_revwalk *walk = NULL;
    git_oid oid;
    int count = 0;

    if (git_revwalk_new(&walk, repo) < 0)
        return -1;
    git_revwalk_sorting(walk, GIT_SORT_TIME);
    if (git_revwalk_push_head(walk) < 0) {
        git_revwalk_free(walk);
        return -1;
    }
    while (count < max_count && git_revwalk_next(&oid, walk) == 0) {
        git_commit *commit = NULL;
        char id[65], date[64];
        const git_signature *author;
        time_t when;
        struct tm tm_value;
        int offset, absolute;

        if (git_commit_lookup(&commit, repo, &oid) < 0)
            continue;
        author = git_commit_author(commit);
        offset = author->when.offset;
        absolute = offset < 0 ? -offset : offset;
        when = (time_t)author->when.time + offset * 60;
        gmtime_r(&when, &tm_value);
        snprintf(date, sizeof(date), "%04d-%02d-%02d %02d:%02d:%02d %c%02d%02d",
            tm_value.tm_year + 1900, tm_value.tm_mon + 1, tm_value.tm_mday,
            tm_value.tm_hour, tm_value.tm_min, tm_value.tm_sec,
            offset < 0 ? '-' : '+', absolute / 60, absolute % 60);
        git_oid_tostr(id, 8, &oid);
        callback(ctx, id, git_commit_summary(commit) ? git_commit_summary(commit) : "", date, author->name);
        git_commit_free(commit);
        count++;
    }
    git_revwalk_free(walk);
    return 0;
}

/* Reads a git revision spec such as HEAD:path, or the staged content when it starts with ':' (":path"). The result is freed with nev_git_free. */
int nev_git_read(git_repository *repo, const char *spec, char **data, size_t *length)
{
    git_object *object = NULL;
    git_blob *blob;
    char *copy;

    *data = NULL;
    *length = 0;
    if (spec[0] == ':') {
        git_index *index = NULL;
        const git_index_entry *entry;
        int result;

        if (git_repository_index(&index, repo) < 0)
            return -1;
        entry = git_index_get_bypath(index, spec + 1, 0);
        if (!entry) {
            git_index_free(index);
            return -1;
        }
        result = git_object_lookup(&object, repo, &entry->id, GIT_OBJECT_BLOB);
        git_index_free(index);
        if (result < 0)
            return -1;
    } else if (git_revparse_single(&object, repo, spec) < 0) {
        return -1;
    }
    if (git_object_type(object) != GIT_OBJECT_BLOB) {
        git_object_free(object);
        return -1;
    }
    blob = (git_blob *)object;
    *length = (size_t)git_blob_rawsize(blob);
    copy = malloc(*length + 1);
    if (!copy) {
        git_object_free(object);
        return -1;
    }
    memcpy(copy, git_blob_rawcontent(blob), *length);
    copy[*length] = 0;
    *data = copy;
    git_object_free(object);
    return 0;
}

struct diff_data {
    nev_hunk_cb hunk;
    nev_line_cb line;
    void *ctx;
    int binary;
};

static int diff_file(const git_diff_delta *delta, float progress, void *payload)
{
    struct diff_data *data = payload;
    (void)progress;
    if (delta->flags & GIT_DIFF_FLAG_BINARY)
        data->binary = 1;
    return 0;
}

static int diff_hunk(const git_diff_delta *delta, const git_diff_hunk *hunk, void *payload)
{
    struct diff_data *data = payload;
    (void)delta;
    data->hunk(data->ctx, hunk->old_start, hunk->old_lines, hunk->new_start, hunk->new_lines);
    return 0;
}

static int diff_line(const git_diff_delta *delta, const git_diff_hunk *hunk, const git_diff_line *line, void *payload)
{
    struct diff_data *data = payload;
    (void)delta;
    (void)hunk;
    if (line->origin == GIT_DIFF_LINE_ADDITION)
        data->line(data->ctx, line->content, line->content_len);
    return 0;
}

/* Returns 1 for binary files, 0 on success and -1 on failure. */
int nev_git_diff(git_repository *repo, const char *path, int staged, nev_hunk_cb hunk, nev_line_cb line, void *ctx)
{
    git_diff_options options = GIT_DIFF_OPTIONS_INIT;
    git_diff *diff = NULL;
    git_object *head = NULL;
    git_tree *tree = NULL;
    char *paths[1];
    struct diff_data data;
    int result;

    paths[0] = (char *)path;
    options.pathspec.strings = paths;
    options.pathspec.count = 1;
    options.context_lines = 0;
    options.flags = GIT_DIFF_IGNORE_WHITESPACE_EOL | GIT_DIFF_DISABLE_PATHSPEC_MATCH;
    data.hunk = hunk;
    data.line = line;
    data.ctx = ctx;
    data.binary = 0;

    if (staged) {
        if (git_revparse_single(&head, repo, "HEAD^{tree}") == 0)
            tree = (git_tree *)head;
        result = git_diff_tree_to_index(&diff, repo, tree, NULL, &options);
    } else {
        result = git_diff_index_to_workdir(&diff, repo, NULL, &options);
    }
    if (result < 0) {
        git_object_free(head);
        return -1;
    }
    result = git_diff_foreach(diff, diff_file, NULL, diff_hunk, diff_line, &data);
    git_diff_free(diff);
    git_object_free(head);
    if (result < 0)
        return -1;
    return data.binary;
}

int nev_git_stage(git_repository *repo, const char *path, int exists)
{
    git_index *index = NULL;
    int result;

    if (git_repository_index(&index, repo) < 0)
        return -1;
    result = exists ? git_index_add_bypath(index, path) : git_index_remove_bypath(index, path);
    if (result == 0)
        result = git_index_write(index);
    git_index_free(index);
    return result < 0 ? -1 : 0;
}

int nev_git_unstage(git_repository *repo, const char *path)
{
    git_object *head = NULL;
    char *paths[1];
    git_strarray pathspec;
    int result;

    paths[0] = (char *)path;
    pathspec.strings = paths;
    pathspec.count = 1;
    if (git_revparse_single(&head, repo, "HEAD") < 0)
        head = NULL;
    result = git_reset_default(repo, head, &pathspec);
    git_object_free(head);
    return result < 0 ? -1 : 0;
}

int nev_git_revert(git_repository *repo, const char *path)
{
    git_checkout_options options = GIT_CHECKOUT_OPTIONS_INIT;
    char *paths[1];

    paths[0] = (char *)path;
    options.checkout_strategy = GIT_CHECKOUT_FORCE | GIT_CHECKOUT_DISABLE_PATHSPEC_MATCH;
    options.paths.strings = paths;
    options.paths.count = 1;
    return git_checkout_index(repo, NULL, &options) < 0 ? -1 : 0;
}

const char *nev_git_last_error(void)
{
    const git_error *error = git_error_last();
    return error && error->message ? error->message : "unknown libgit2 error";
}
