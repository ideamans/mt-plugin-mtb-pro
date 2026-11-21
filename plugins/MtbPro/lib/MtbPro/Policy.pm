package MtbPro::Policy;

# どのエンドポイントを開けておくか（プラグインの設定。システムの範囲だけ）。
#
# 構築のあいだは全部を開け、運用に入ったら危ないものを閉じる、という使い方のためのもの。
# 設定は2つ:
#   restricted        0 = すべて許可（既定・構築時）、1 = allowed_endpoints に挙げたものだけ（運用時）
#   allowed_endpoints 許可するエンドポイント ID（チェックボックス。1つなら文字列、複数なら配列）
#
# **一度絞ったら、版を上げて増えたエンドポイントは閉じたまま。** 許可を「挙げたものだけ」で
# 持つのはそのため（閉じるものを挙げる形だと、新しい危ないエンドポイントが黙って開く）。
#
# 本体の pre_run_data_api コールバックは実行を止められない（戻り値を見ない）ので、
# MtbPro のエンドポイントは config.yaml の handler をすべてここの run にし、本来の
# ハンドラを mtbpro_handler に書く。本体のエンドポイントはここでは絞れない。
#
# 設定を変える口は Data API に作らない。開け閉めは管理画面（システム > プラグイン）でだけ。
# API の鍵を持つエージェントが自分で開けられないようにするため。

use strict;
use warnings;

use MT::Util ();

# 危なさの順。label と note は config.yaml の l10n_lexicon に訳がある。
our @GROUPS = (
    {   id        => 'read',
        label     => 'Read only',
        note      => 'Changes nothing.',
        endpoints => [qw(get_theme_export_settings list_block_editor_blocks get_block_editor_block get_site_data_api get_directory)],
    },
    {   id        => 'content',
        label     => 'Content',
        note      => 'Changes entries, pages, assets and blocks, with the same permissions as the admin screen.',
        endpoints => [
            qw(update_entry_author update_page_author replace_asset
                create_block_editor_block update_block_editor_block delete_block_editor_block
                update_theme_export_settings)
        ],
    },
    {   id        => 'files',
        label     => 'Files on the server',
        note      => 'Writes and deletes files in themes and under the site path. They also need MtbProAllowFileUpload 1 in mt-config.cgi.',
        endpoints => [qw(upload_theme_file upload_site_file delete_site_file)],
    },
    {   id        => 'access',
        label     => 'Access and users',
        note      => 'Issues passwords, opens the Data API of a site, and registers, changes or deletes users. The most dangerous group.',
        endpoints => [qw(issue_api_password update_site_data_api export_users_bulk import_users_bulk synchronize_directory)],
    },
    {   id        => 'migration',
        label     => 'Migration',
        note      => 'Writes entries, categories, assets and templates with the IDs and dates given, bypassing publishing, revisions and callbacks. They also need MtbProAllowObjectSync 1 in mt-config.cgi. Close them when the migration is over.',
        endpoints => [qw(sync_objects restore_asset_file)],
    },
);

# 閉じられないもの。監査ログを読む口（運用でこそ要る）と、この設定を読む口（なぜ断られたかを知るため）。
our %ALWAYS = map { $_ => 1 } qw(list_audit_logs get_audit_log get_endpoint_policy);

# 運用に入るときのおすすめ（読み取りとコンテンツ）。
our @RECOMMENDED = qw(read content);

my %GROUP_OF = map {
    my $g = $_;
    map { $_ => $g->{id} } @{ $g->{endpoints} }
} @GROUPS;

sub group_of { $GROUP_OF{ $_[0] } }

sub recommended_endpoints {
    my %rec = map { $_ => 1 } @RECOMMENDED;
    map { @{ $_->{endpoints} } } grep { $rec{ $_->{id} } } @GROUPS;
}

sub plugin { MT->component('MtbPro') }

sub _config {
    my $p = plugin() or return {};
    $p->get_config_hash('system') || {};
}

sub restricted { _config()->{restricted} ? 1 : 0 }

# 保存された許可の一覧。一度も保存していなければ undef。
sub _saved_list {
    my $v = _config()->{allowed_endpoints};
    return undef unless defined $v;
    [ grep { defined && length } ref $v eq 'ARRAY' ? @$v : split /[\s,]+/, $v ];
}

sub is_allowed {
    my ($id) = @_;
    return 1 if $ALWAYS{$id};
    return 1 unless restricted();
    my %ok = map { $_ => 1 } @{ _saved_list() || [] };
    $ok{$id} ? 1 : 0;
}

# config.yaml の handler。許可を見てから本来のハンドラ（mtbpro_handler）に渡す。
sub run {
    my ( $app, $endpoint ) = @_;
    my $id = $endpoint->{id};
    unless ( is_allowed($id) ) {
        return $app->error(
            "This endpoint ($id) is turned off in the MtbPro plugin settings. A system administrator can turn it on in the admin screen (System > Plugins > MtbPro > Settings); it cannot be changed through the Data API.",
            403
        );
    }
    my $code = $endpoint->{_mtbpro_handler_ref} ||= $app->handler_to_coderef( $endpoint->{mtbpro_handler} );
    return $app->error( "No handler for $id.", 500 ) unless $code;
    $code->( $app, $endpoint );
}

# GET /endpointPolicy。サインインしていれば誰でも読める（断られた理由を知るため）。
sub get_endpoint_policy {
    my ( $app, $endpoint ) = @_;
    my $restricted = restricted();
    my %rec = map { $_ => 1 } @RECOMMENDED;
    my @items;
    for my $g (@GROUPS) {
        push @items, map { +{ id => $_, group => $g->{id}, allowed => is_allowed($_) ? \1 : \0 } } @{ $g->{endpoints} };
    }
    push @items, map { +{ id => $_, group => 'always', allowed => \1 } } sort keys %ALWAYS;
    +{  restricted   => $restricted ? \1 : \0,
        fileUpload   => MT->config->MtbProAllowFileUpload ? \1 : \0,
        groups       => [ map { +{ id => $_->{id}, label => $_->{label}, note => $_->{note}, recommended => $rec{ $_->{id} } ? \1 : \0 } } @GROUPS ],
        totalResults => scalar @items,
        items        => \@items,
    };
}

# プラグインの設定画面（システム）。表は @GROUPS から作る（エンドポイントを足したらここに出る）。
# 一覧は「チェックしたものだけ許可する」のときだけ見せる。隠しているあいだもチェックは送られ、保存される。
sub config_template {
    my ( $plugin, $param, $scope ) = @_;
    my $saved   = _saved_list();
    my %checked = map { $_ => 1 } @{ $saved || [ recommended_endpoints() ] };
    my $r       = restricted();
    my %rec     = map { $_ => 1 } recommended_endpoints();

    require MtbPro::OpenAPI;
    my $h = sub { MT::Util::encode_html( $_[0] ) };
    my $out = <<HTML;
<p><__trans phrase="Choose which MtbPro endpoints the Data API answers. Open everything while building the site, and close the dangerous ones before it goes into operation. This can only be changed here, not through the Data API."></p>
<div class="form-group">
  <div class="form-check">
    <input type="radio" class="form-check-input" id="mtbpro-restricted-0" name="restricted" value="0" onchange="mtbproToggle()"@{[ $r ? '' : ' checked="checked"' ]}>
    <label class="form-check-label" style="font-weight:normal" for="mtbpro-restricted-0"><__trans phrase="Allow all endpoints (while building)"></label>
  </div>
  <div class="form-check">
    <input type="radio" class="form-check-input" id="mtbpro-restricted-1" name="restricted" value="1" onchange="mtbproToggle()"@{[ $r ? ' checked="checked"' : '' ]}>
    <label class="form-check-label" style="font-weight:normal" for="mtbpro-restricted-1"><__trans phrase="Allow only the endpoints checked below (in operation)"></label>
  </div>
</div>
<div id="mtbpro-endpoints"@{[ $r ? '' : ' style="display:none"' ]}>
<p>
  <button type="button" class="btn btn-default btn-sm" onclick="mtbproCheck('recommended')"><__trans phrase="Check the recommended (read only and content)"></button>
  <button type="button" class="btn btn-default btn-sm" onclick="mtbproCheck('all')"><__trans phrase="Check all"></button>
  <button type="button" class="btn btn-default btn-sm" onclick="mtbproCheck('none')"><__trans phrase="Uncheck all"></button>
</p>
HTML
    for my $g (@GROUPS) {
        $out .= qq{<fieldset class="mb-4" id="mtbpro-group-$g->{id}"><h4 class="mt-3 mb-1"><__trans phrase="$g->{label}"></h4>\n};
        $out .= qq{<p class="text-muted mb-2"><__trans phrase="$g->{note}"></p>\n};
        for my $id ( @{ $g->{endpoints} } ) {
            my $spec    = MtbPro::OpenAPI->can("spec_$id");
            my $summary = $spec ? $spec->()->{summary} : $id;
            my $verb    = _verb($id);
            $out .= sprintf
                qq{<div class="form-check"><input type="checkbox" class="form-check-input mtbpro-endpoint" id="mtbpro-ep-%s" name="allowed_endpoints" value="%s" data-recommended="%d"%s><label class="form-check-label" style="font-weight:normal" for="mtbpro-ep-%s"><__trans phrase="%s"> <code>%s</code></label></div>\n},
                $id, $id, $rec{$id} ? 1 : 0, $checked{$id} ? ' checked="checked"' : '', $id, $h->($summary), $h->("$verb $id");
        }
        $out .= "</fieldset>\n";
    }
    $out .= <<'HTML';
</div>
<p class="text-muted"><__trans phrase="The audit log and this setting can always be read through the Data API. Calls to a closed endpoint are refused with 403 and recorded in the audit log."></p>
<script>
function mtbproToggle() {
  var on = document.getElementById('mtbpro-restricted-1').checked;
  document.getElementById('mtbpro-endpoints').style.display = on ? '' : 'none';
}
function mtbproCheck(which) {
  document.querySelectorAll('input.mtbpro-endpoint').forEach(function (el) {
    el.checked = which === 'all' || (which === 'recommended' && el.getAttribute('data-recommended') === '1');
  });
}
</script>
HTML
    $out;
}

my %VERB;

sub _verb {
    my ($id) = @_;
    unless (%VERB) {
        my $endpoints = plugin() ? plugin()->registry( 'applications', 'data_api', 'endpoints' ) : [];
        $VERB{ $_->{id} } = uc( $_->{verb} || 'GET' ) for @{ $endpoints || [] };
    }
    $VERB{$id} || '';
}

1;
