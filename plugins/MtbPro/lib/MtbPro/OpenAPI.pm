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

my $upload_note = 'Writes a file on the server. Needs "MtbProAllowFileUpload 1" in mt-config.cgi.';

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
            settings          => { type => 'object', description => 'Settings per exporter, in the form MT stores them.' },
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
        description => 'Replaces the Web Services Password and returns the new one. It is returned only once and cannot be retrieved again. user_id may be "me".',
        permissions => '- the user themselves, or edit_other_profile',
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

# config.yaml の openapi_handler から呼ばれる。spec_<エンドポイントID>。
for my $id ( keys %SPECS ) {
    no strict 'refs';
    *{"spec_$id"} = sub { $SPECS{$id} };
}

sub endpoint_ids { sort keys %SPECS }

1;
