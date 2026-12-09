package MtbPro::OpenAPI;

# エンドポイントの OpenAPI 定義。MT の / （mtb openapi）に出る。
#
# mtb 側の拡張（mtb-plugin-pro の spec.json）は手で書いた別物で、
# ここから生成してはいない。パラメータを変えたら両方を直すこと。

use strict;
use warnings;

my $ERROR = { '$ref' => '#/components/schemas/ErrorContent' };

sub _form {
    my (%props) = @_;
    +{ content => { 'application/x-www-form-urlencoded' => { schema => { type => 'object', properties => \%props } } } };
}

sub _multipart {
    my (%props) = @_;
    +{ content => { 'multipart/form-data' => { schema => { type => 'object', properties => \%props } } } };
}

sub _spec {
    my (%a) = @_;
    my $ok = $a{schema} ? { 'application/json' => { schema => $a{schema} } } : { 'application/json' => { schema => { type => 'object' } } };
    +{  tags        => $a{tags},
        summary     => $a{summary},
        description => "$a{description}\n\nProvided by the MtbPro plugin.\n\n#### Permissions\n\n$a{permissions}\n",
        ( $a{parameters} ? ( parameters  => $a{parameters} ) : () ),
        ( $a{body}       ? ( requestBody => $a{body} )       : () ),
        responses => {
            200 => { description => 'OK', content => $ok },
            map { $_ => { description => 'Error', content => { 'application/json' => { schema => $ERROR } } } } qw(400 403 404 409),
        },
    };
}

my $author_body = _form(
    authorId   => { type => 'integer', description => 'ID of the new author.' },
    authorName => { type => 'string',  description => 'Sign-in name of the new author. Use instead of authorId.' },
);

my $upload_note = 'Writes a file on the server. File writing must be turned on: by "MtbProAllowFileUpload 1" in mt-config.cgi (or the environment), or, when mt-config.cgi does not set it, by a system administrator in the plugin settings. Off by default.';

my %SPECS = (
    update_entry_author => _spec(
        tags        => ['Entries'],
        summary     => 'Change the author of an entry',
        description => 'Give the new author with either authorId or authorName. The entry is saved and republished like an ordinary update.',
        permissions => "- edit_all_posts on the site\n- the new author needs create_post on the site",
        body        => $author_body,
        schema      => { '$ref' => '#/components/schemas/entry' },
    ),
    update_page_author => _spec(
        tags        => ['Pages'],
        summary     => 'Change the author of a page',
        description => 'Give the new author with either authorId or authorName. The page is saved and republished like an ordinary update.',
        permissions => "- manage_pages on the site\n- the new author needs manage_pages on the site",
        body        => $author_body,
        schema      => { '$ref' => '#/components/schemas/page' },
    ),
    upload_theme_file => _spec(
        tags        => ['Themes'],
        summary     => 'Upload a file into a theme directory',
        description => "Put one file under ThemesDirectory/<theme_id>/<path>. Uploading theme.yaml makes the theme available. $upload_note",
        permissions => '- system administrator',
        body        => _multipart(
            file      => { type => 'string',  format => 'binary', description => 'The file.' },
            path      => { type => 'string',  description => 'Directory inside the theme (e.g. templates or blog_static/css).' },
            overwrite => { type => 'boolean', description => 'Overwrite an existing file (default true).' },
        ),
    ),
    get_theme_export_settings => _spec(
        tags        => ['Themes'],
        summary     => 'Retrieve the theme export settings of a site',
        description => 'The settings the theme export screen saves, including the static folders (blog_static_files). Applying a theme clears them.',
        permissions => '- export_theme on the site',
    ),
    update_theme_export_settings => _spec(
        tags        => ['Themes'],
        summary     => 'Update the theme export settings of a site',
        description => 'Give staticDirectories (folder names under the site path) and/or settings (exporter id to parameters). Exporters left out of settings are kept.',
        permissions => '- export_theme on the site',
        body        => _form(
            staticDirectories => { type => 'array',  items => { type => 'string' }, description => 'Folders to include as static files.' },
            settings          => { type => 'object', description => 'Settings per exporter, in the form MT stores them. Only the parameters each exporter has (get lists them); values are strings or arrays of strings, and *_ids are numeric IDs (otherwise 400).' },
        ),
    ),
    list_block_editor_blocks => _spec(
        tags        => ['BlockEditor'],
        summary     => 'Retrieve the custom blocks of a site (site 0 for global blocks)',
        description => 'Custom blocks of MTBlockEditor, in the same shape as its block export.',
        permissions => '- edit_be_blocks (edit_templates)',
    ),
    get_block_editor_block => _spec(
        tags        => ['BlockEditor'],
        summary     => 'Retrieve a custom block',
        description => 'Custom block of MTBlockEditor, in the same shape as its block export.',
        permissions => '- edit_be_blocks (edit_templates)',
    ),
    create_block_editor_block => _spec(
        tags        => ['BlockEditor'],
        summary     => 'Create a custom block',
        description => 'The block takes the fields of the block export: identifier, label, html, class_name, icon, can_remove_block, wrap_root_block, preview_header, block_display_options, show_preview. identifier (letters, digits and _ only) and label are required. html is block markup (<!-- mt-beb --><p>...</p><!-- /mt-beb -->), not raw HTML; the wrapper comes from class_name and wrap_root_block.',
        permissions => '- edit_be_blocks (edit_templates)',
        body        => _form( block => { type => 'object', description => 'The block.' } ),
    ),
    update_block_editor_block => _spec(
        tags        => ['BlockEditor'],
        summary     => 'Update a custom block',
        description => 'Only the fields given are changed.',
        permissions => '- edit_be_blocks (edit_templates)',
        body        => _form( block => { type => 'object', description => 'The fields to change.' } ),
    ),
    delete_block_editor_block => _spec(
        tags        => ['BlockEditor'],
        summary     => 'Delete a custom block',
        description => 'Entries that use the block keep their HTML.',
        permissions => '- edit_be_blocks (edit_templates)',
    ),
    issue_api_password => _spec(
        tags        => ['Users'],
        summary     => 'Issue a new Web Services Password',
        description => 'Replaces the Web Services Password and returns the new one. It is returned only once and cannot be retrieved again. user_id may be "me". Disabled by default: it works only when the environment variable MTBPRO_ENABLE_API_PASSWORD_ISSUE=1 is set for the MT process (otherwise 403).',
        permissions => '- the user themselves, or edit_other_profile (only a system administrator can issue one for a system administrator or a disabled user)',
    ),
    get_site_data_api => _spec(
        tags        => ['Sites'],
        summary     => 'Retrieve whether the Data API is allowed on a site',
        description => 'The Web Services setting of the site.',
        permissions => '- system administrator',
    ),
    update_site_data_api => _spec(
        tags        => ['Sites'],
        summary     => 'Allow or disallow the Data API on a site',
        description => 'The Web Services setting of the site. Cannot change it when DataAPIDisableSite is fixed in mt-config.cgi.',
        permissions => '- system administrator',
        body        => _form( enabled => { type => 'boolean', description => 'Allow the Data API.' } ),
    ),
    replace_asset => _spec(
        tags        => ['Assets'],
        summary     => 'Replace the file of an asset, keeping its ID and URL',
        description => 'The new file must have the same extension. Thumbnails are regenerated on demand and image dimensions are read again.',
        permissions => '- edit_assets on the site',
        body        => _multipart( file => { type => 'string', format => 'binary', description => 'The new file.' } ),
        schema      => { '$ref' => '#/components/schemas/asset' },
    ),
    upload_site_file => _spec(
        tags        => ['Sites'],
        summary     => 'Upload a file under the site path without making it an asset',
        description => "For files assets cannot hold (.js, .html and so on). Extensions are limited to MtbProFileExtensions. A file that belongs to an asset is refused (409); use the asset endpoints. $upload_note",
        permissions => '- system administrator',
        body        => _multipart(
            file      => { type => 'string',  format => 'binary', description => 'The file.' },
            path      => { type => 'string',  description => 'Directory under the site path (e.g. /js).' },
            overwrite => { type => 'boolean', description => 'Overwrite an existing file (default true).' },
        ),
    ),
    delete_site_file => _spec(
        tags        => ['Sites'],
        summary     => 'Delete a file under the site path',
        description => "One file at a time (a directory is refused). Extensions are limited to MtbProFileExtensions. A file that belongs to an asset is refused (409). $upload_note",
        permissions => '- system administrator',
        parameters  => [ { name => 'path', in => 'query', required => \1, schema => { type => 'string' }, description => 'File under the site path (e.g. /js/app.js).' } ],
    ),
);

my $mta_note = 'Needs Enterprise.pack (Movable Type Advanced); without it the answer is 409.';
$SPECS{get_directory} = _spec(
    tags        => ['Users'],
    summary     => 'Check the user directory setup (Movable Type Advanced, LDAP)',
    description => 'How users are managed (Movable Type or LDAP), whether bulk import/export or synchronization can be used, and checks for the settings that make synchronization silently do nothing: administrators not linked to LDAP, LDAPUserSyncAttributes empty, LDAPGroupFilter empty. Works on any Movable Type (enterprise is false without Enterprise.pack). With test=true it also searches LDAP and counts users and groups, changing nothing.',
    permissions => '- system administrator',
    parameters  => [ { name => 'test', in => 'query', schema => { type => 'boolean' }, description => 'Also connect to LDAP and count users and groups.' } ],
);
$SPECS{synchronize_directory} = _spec(
    tags        => ['Users'],
    summary     => 'Synchronize users and groups with LDAP and report what changed',
    description => "Runs the same synchronization as POST /users/synchronize and /groups/synchronize, and compares before and after: users and groups created, changed (with old and new values) and removed, and the warnings and errors Movable Type wrote only to its log. status is failed when anything failed, even where Movable Type itself would answer success. Needs AuthenticationModule LDAP and ExternalUserManagement 1 (409 otherwise). $mta_note",
    permissions => '- system administrator',
    body        => _form(
        users  => { type => 'boolean', description => 'Synchronize users (default true).' },
        groups => { type => 'boolean', description => 'Synchronize groups (default true when ExternalGroupManagement is on).' },
    ),
);
$SPECS{export_users_bulk} = _spec(
    tags        => ['Users'],
    summary     => 'Export users as rows for bulk import',
    description => 'Every user as an update row (command, name, newName, displayName, email, language) in UTF-8: JSON items, or CSV in csv with output=csv. The core GET /users/export returns Shift_JIS on Japanese installations; this does not. Works on any Movable Type.',
    permissions => '- system administrator',
    parameters  => [ { name => 'output', in => 'query', schema => { type => 'string', enum => [ 'json', 'csv' ] }, description => 'json (default) or csv.' } ],
);
$SPECS{import_users_bulk} = _spec(
    tags        => ['Users'],
    summary     => 'Register, update and delete users in bulk, with a result for each row',
    description => "Give rows as users (JSON array of {command: register|update|delete, name, ...}) or file (CSV in any encoding; the header line of an export is skipped). Missing columns are filled (register needs 13 in the core format). Each row is checked first (existing names, missing users, initial passwords) and the result says which rows were applied. validateOnly checks without writing. Refused under external user management (use POST /directory/synchronize). $mta_note",
    permissions => '- system administrator',
    body        => _multipart(
        users        => { type => 'string',  description => 'JSON array of rows. register: name, displayName, email, language, password. update: name, newName, displayName, email, language. delete: name.' },
        file         => { type => 'string',  format => 'binary', description => 'CSV file instead of users.' },
        encoding     => { type => 'string',  description => 'Encoding of file (default guess).' },
        validateOnly => { type => 'boolean', description => 'Check the rows without writing.' },
    ),
);

$SPECS{list_audit_logs} = _spec(
    tags        => ['AuditLogs'],
    summary     => 'Retrieve the Data API audit log',
    description => 'Every Data API call that changes something (and reads, when MtbProAuditReads is on), with who, when, what was sent and the result. Secrets are redacted; uploaded files are recorded by name, size and SHA-256. Times are UTC; since and until without an offset are read in DefaultTimezone, and the list has the UTC range used (range). There is no endpoint to delete entries.',
    permissions => '- system administrator',
    parameters  => [
        map { { name => $_->[0], in => 'query', schema => { type => $_->[1] }, description => $_->[2] } }
            [ since     => 'string',  'From this date (2026-10-25 or 2026-10-25T09:00:00+09:00; without an offset it is read in DefaultTimezone).' ],
            [ until     => 'string',  'Up to this date (a date alone includes that whole day).' ],
            [ userName  => 'string',  'Sign-in name of the caller.' ],
            [ userId    => 'integer', 'ID of the caller.' ],
            [ siteId    => 'integer', 'Site the call was made in.' ],
            [ endpoint  => 'string',  'Endpoint ID (update_entry, upload_asset and so on).' ],
            [ method    => 'string',  'HTTP method.' ],
            [ status    => 'integer', 'HTTP status of the result (0 = did not complete).' ],
            [ failed    => 'boolean', 'Only calls that did not succeed (status other than 200).' ],
            [ note      => 'string',  'Part of the note mtb sent (X-MTB-Audit-Note).' ],
            [ includeAuditReads => 'boolean', 'Also list the reads of this audit log (left out by default so that paging stays stable).' ],
            [ limit     => 'integer', 'Default 50, at most 1000.' ],
            [ offset    => 'integer', 'Offset.' ],
            [ sortOrder => 'string',  'descend (newest first, default) or ascend.' ],
    ],
);
$SPECS{get_audit_log} = _spec(
    tags        => ['AuditLogs'],
    summary     => 'Retrieve one entry of the Data API audit log',
    description => 'One audit log entry.',
    permissions => '- system administrator',
);

$SPECS{get_endpoint_policy} = _spec(
    tags        => ['MtbPro'],
    summary     => 'Retrieve which MtbPro endpoints are open and usable',
    description => 'A catalog of what the caller can use now. version is the installed MtbPro; you is the caller (name, superuser); enterprise and ldapSync tell whether Enterprise.pack and LDAP synchronization are set up. Each item has usable (every condition together: the plugin settings, the user list, being a system administrator, the switches, Enterprise.pack, LDAP), blockedBy (all reasons it would be refused: setting, user, superuser, switch:file_upload, switch:object_sync, enterprise, ldap, env:MTBPRO_ENABLE_API_PASSWORD_ISSUE) and requires (its preconditions; sitePermission is checked per site at call time and is not judged here). Also whether the MtbPro endpoints are restricted (restricted), and for each endpoint its group (read, content, files, access, migration, always), and the two switches (fileUpload, objectSync; switches[].forcedBy is config when mt-config.cgi or the environment forces it), apiPasswordIssue (issuing Web Services Passwords; on only when the environment variable MTBPRO_ENABLE_API_PASSWORD_ISSUE=1 is set for the MT process; off by default) and whether it is allowed. A closed endpoint answers 403. Which ones are open is chosen in the admin screen (System > Plugins > MtbPro > Settings); there is no endpoint to change it. This endpoint and the audit log are always open.',
    permissions => '- any signed-in user',
);

my $sync_note = 'For migrations only: migration writing must be turned on, by "MtbProAllowObjectSync 1" in mt-config.cgi (or the environment) or, when mt-config.cgi does not set it, by a system administrator in the plugin settings. Off by default. Objects are saved directly, so nothing is republished, no revision is kept and the save callbacks of the admin screen do not run (republish afterwards).';
$SPECS{sync_objects} = _spec(
    tags        => ['MtbPro'],
    summary     => 'Write objects with their IDs and dates kept, comparing first',
    description => "Brings entries, pages, categories, folders, assets, templates, archive mappings and custom field definitions to the values given, keeping the ID, the created and modified dates and the author. Each object is compared with what this MT has: the same (blank and control characters aside) is left alone, a missing one is created with its ID, a different one is updated column by column. Something changed here after since is kept unless prefer=source or force names it (targetChanged, bothChanged, unknown); a different object created here after since with the same ID is never written (idCollision). Without commit=true nothing is written (a preview). Nothing is ever deleted. $sync_note",
    permissions => '- system administrator',
    body        => _form(
        objects => { type => 'string', description => 'JSON array of {type, id, values, tags, categories:[{id, primary}], assets:[{id, embedded}], file:{sha256}}. type is the element name of a Movable Type backup (entry, page, category, folder, image, file, audio, video, template, templatemap, field); values holds columns and meta (field.<basename>) as in a backup.' },
        since   => { type => 'string',  description => 'When this MT was copied from the source (YYYYMMDDhhmmss, site time). Changes here after it are protected.' },
        prefer  => { type => 'string',  description => 'target (default: keep changes made here) or source (overwrite them).' },
        force   => { type => 'string',  description => 'Comma separated type:id to write even if changed here (not idCollision).' },
        commit  => { type => 'boolean', description => 'Write (default false: preview only).' },
    ),
);
$SPECS{restore_asset_file} = _spec(
    tags        => ['Assets'],
    summary     => 'Put the file of an asset in place without changing the asset',
    description => "Writes the file to the path the asset already has (creating directories), even when no file is there yet, which replace refuses. The asset itself (ID, URL, dates) is not saved. The same file is not written again. $sync_note $upload_note",
    permissions => '- system administrator',
    body        => _multipart(
        file   => { type => 'string', format => 'binary', description => 'The file.' },
        sha256 => { type => 'string', description => 'Expected SHA-256 of the file (refused if it does not match).' },
    ),
);

# config.yaml の openapi_handler から呼ばれる。spec_<エンドポイントID>。
for my $id ( keys %SPECS ) {
    no strict 'refs';
    *{"spec_$id"} = sub { $SPECS{$id} };
}

sub endpoint_ids { sort keys %SPECS }

1;
