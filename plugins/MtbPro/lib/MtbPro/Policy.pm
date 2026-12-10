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
use MtbPro::Util ();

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
        note      => 'Writes and deletes files in themes and under the site path. File writing must also be turned on (the switch above).',
        endpoints => [qw(upload_theme_file upload_site_file delete_site_file)],
    },
    {   id        => 'access',
        label     => 'Access and users',
        note      => 'Issues passwords, opens the Data API of a site, and registers, changes or deletes users. The most dangerous group.',
        # issue_api_password は、ここで開けても環境変数 MTBPRO_ENABLE_API_PASSWORD_ISSUE=1 が無ければ動かない（既定 OFF）
        endpoints => [qw(issue_api_password update_site_data_api export_users_bulk import_users_bulk synchronize_directory)],
    },
    {   id        => 'migration',
        label     => 'Migration',
        note      => 'Writes entries, categories, assets and templates with the IDs and dates given, bypassing publishing, revisions and callbacks. Migration writing must also be turned on (the switch above). Turn it off when the migration is over.',
        endpoints => [qw(sync_objects restore_asset_file)],
    },
);

# 閉じられないもの。監査ログを読む口（運用でこそ要る）と、この設定を読む口（なぜ断られたかを知るため）。
our %ALWAYS = map { $_ => 1 } qw(list_audit_logs get_audit_log get_endpoint_policy);

# エンドポイントごとの前提（プラグインの設定の開け閉めのほか）。endpointPolicy が、呼んだ人がいま使えるかを
# まとめて返すためのもの。**ハンドラが実際に断る条件と同じにする**（ハンドラの require_* を足したらここも足す。
# 88_catalog.t が、usable: false のものを実際に呼んで断られることを確かめる）。
#   superuser       システム管理者だけ（require_superuser。スイッチの require_switch も先にこれを見る）
#   switch:<名前>   重要なスイッチ（MtbPro::Util::%SWITCHES）が ON であること
#   enterprise      Enterprise.pack（Movable Type Advanced）
#   ldap            AuthenticationModule LDAP と ExternalUserManagement 1（同期）
#   env:<名前>      MT のプロセスの環境変数 <名前> が 1 であること。管理画面・mt-config.cgi・MtbProAllowAll では
#                   満たせない（いまは Webサービスパスワードの発行の MTBPRO_ENABLE_API_PASSWORD_ISSUE だけ。既定 OFF）
#   sitePermission  サイトの権限（記事の編集・アセットの編集・カスタムブロック・テーマの書き出し）。サイトごとに
#                   違うので、ここでは判断しない（システム管理者なら常に満たす）
our %REQUIRES = (
    get_theme_export_settings    => [qw(sitePermission)],
    update_theme_export_settings => [qw(sitePermission)],
    list_block_editor_blocks     => [qw(sitePermission)],
    get_block_editor_block       => [qw(sitePermission)],
    create_block_editor_block    => [qw(sitePermission)],
    update_block_editor_block    => [qw(sitePermission)],
    delete_block_editor_block    => [qw(sitePermission)],
    update_entry_author          => [qw(sitePermission)],
    update_page_author           => [qw(sitePermission)],
    replace_asset                => [qw(sitePermission)],
    # 環境変数で開けたときだけ。自分の分は誰でも。ほかの人の分はプロフィールを編集できる人（システム管理者と
    # 無効のユーザーの分はシステム管理者だけ。相手ごとに違うので、ここでは判断しない）
    issue_api_password           => [qw(env:MTBPRO_ENABLE_API_PASSWORD_ISSUE)],
    get_site_data_api            => [qw(superuser)],
    update_site_data_api         => [qw(superuser)],
    get_directory                => [qw(superuser)],
    export_users_bulk            => [qw(superuser)],
    import_users_bulk            => [qw(superuser enterprise)],
    synchronize_directory        => [qw(superuser enterprise ldap)],
    upload_theme_file            => [qw(superuser switch:file_upload)],
    upload_site_file             => [qw(superuser switch:file_upload)],
    delete_site_file             => [qw(superuser switch:file_upload)],
    sync_objects                 => [qw(superuser switch:object_sync)],
    restore_asset_file           => [qw(superuser switch:object_sync switch:file_upload)],
    list_audit_logs              => [qw(superuser)],
    get_audit_log                => [qw(superuser)],
    get_endpoint_policy          => [],
);

# 呼んだ人がいま、その前提を満たしているか（sitePermission は判断しないので満たしたことにする）。
sub _meets {
    my ( $req, $user ) = @_;
    return $user && $user->is_superuser ? 1 : 0 if $req eq 'superuser';
    return MtbPro::Util::switch_state($1)->{enabled} ? 1 : 0 if $req =~ /\Aswitch:(\w+)\z/;
    return defined $ENV{$1} && $ENV{$1} eq '1' ? 1 : 0 if $req =~ /\Aenv:(\w+)\z/;
    if ( $req eq 'enterprise' || $req eq 'ldap' ) {
        require MtbPro::DataAPI::Directory;
        return $req eq 'enterprise' ? MtbPro::DataAPI::Directory::enterprise() : MtbPro::DataAPI::Directory::ldap_sync();
    }
    1;
}

# 1本ぶんの判定。blockedBy は断られる理由をすべて（関所で見る順: setting → user → 前提の順）。
sub item_of {
    my ( $id, $user ) = @_;
    my $allowed  = is_allowed($id);
    my $requires = $REQUIRES{$id} || [];
    my @blocked;
    push @blocked, 'setting' unless $allowed;
    push @blocked, 'user' unless $ALWAYS{$id} || user_allowed($user);
    push @blocked, grep { !_meets( $_, $user ) } @$requires;
    +{  id        => $id,
        group     => group_of($id) || 'always',
        allowed   => $allowed ? \1 : \0,
        usable    => @blocked ? \0 : \1,
        blockedBy => \@blocked,
        requires  => [@$requires],
    };
}

# 運用に入るときのおすすめ（読み取りとコンテンツ）。
our @RECOMMENDED = qw(read content);

my %GROUP_OF = map {
    my $g = $_;
    map { $_ => $g->{id} } @{ $g->{endpoints} }
} @GROUPS;

sub group_of { $GROUP_OF{ $_[0] } }

# 監査ログが書けないときに断る段か（mt-config.cgi の MtbProAuditRequiredGroups。カンマか空白区切り。none で無し）
sub audit_required {
    my ($group) = @_;
    return 0 unless $group;
    my $v = MT->config->MtbProAuditRequiredGroups;
    $v = '' unless defined $v;
    my %g = map { lc($_) => 1 } grep {length} split /[\s,]+/, $v;
    $g{ lc $group } ? 1 : 0;
}

sub recommended_endpoints {
    my %rec = map { $_ => 1 } @RECOMMENDED;
    map { @{ $_->{endpoints} } } grep { $rec{ $_->{id} } } @GROUPS;
}

sub plugin { MT->component('MtbPro') }

sub _config {
    my $p = plugin() or return {};
    $p->get_config_hash('system') || {};
}

# 既定は絞る（安全側）。値が無い（一度も保存していない・空で保存された）ときも絞る
sub restricted {
    my $v = _config()->{restricted};
    defined $v && $v ne '' ? ( $v ? 1 : 0 ) : 1;
}

# 保存された許可の一覧。一度も保存していなければ undef。
sub _saved_list {
    my $v = _config()->{allowed_endpoints};
    return undef unless defined $v;
    [ grep { defined && length } ref $v eq 'ARRAY' ? @$v : split /[\s,]+/, $v ];
}

sub is_allowed {
    my ($id) = @_;
    return 1 if $ALWAYS{$id};
    return 1 if MtbPro::Util::allow_all();
    return 1 unless restricted();
    my %ok = map { $_ => 1 } @{ _saved_list() || [] };
    $ok{$id} ? 1 : 0;
}

# 使えるユーザーを絞る（構築者だけに使わせる）。「全員に許可する」なら絞らない（既定）。
# 照合は ID で行う。名前で照合すると、システム管理者が Data API でユーザー名を付け替えて（許可された人の名前を
# 自分に付けて）通れてしまう。設定画面の名前は保存のときに ID に直す（save_config_filter）。
sub users_restricted { _config()->{all_users} // 1 ? 0 : 1 }

sub user_allowed {
    my ($user) = @_;
    return 1 if MtbPro::Util::allow_all();
    return 1 unless users_restricted();
    return 0 unless $user && $user->id;
    my %ok = map { $_ => 1 } @{ _config()->{allowed_user_ids} || [] };
    $ok{ $user->id } ? 1 : 0;
}

# 設定画面の保存（MT::Plugin::save_config から呼ばれる）。テキストエリアのユーザー名を ID に直して持つ。
# 見つからない名前は ID にならない（誰も通さない）。画面で「見つからない」と出す
sub save_config_filter {
    my ( $cb, $plugin, $data, $scope ) = @_;
    return 1 unless ( $scope || '' ) eq 'system';
    my @names = _user_lines( $data->{allowed_users} );
    my @ids;
    for my $n (@names) {
        my $u = MT->model('author')->load( { name => $n, type => 1 } );
        push @ids, $u->id if $u;
    }
    $data->{allowed_user_ids} = \@ids;
    $data->{all_users} = $data->{all_users} ? 1 : 0;
    1;
}

sub _user_lines {
    my ($text) = @_;
    my %seen;
    grep { length && !$seen{$_}++ } map { s/\A\s+|\s+\z//gr } split /\r?\n/, ( defined $text ? $text : '' );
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
    unless ( $ALWAYS{$id} || user_allowed( $app->user ) ) {
        my $name = $app->user ? $app->user->name : '';
        return $app->error(
            "MtbPro is limited to the users listed in the MtbPro plugin settings, and '$name' is not one of them. A system administrator can change the list in the admin screen (System > Plugins > MtbPro > Settings); it cannot be changed through the Data API.",
            403
        );
    }
    # 監査ログが書けなかったとき（Audit::pre_run が最小限の行も書けなかった）、危ない段は断る（D-M2）。
    # 跡を残さずにファイルを書く・利用者を変える・移行の書き込みをする、をさせないため。
    # 段は MtbProAuditRequiredGroups（既定 files,access,migration）。監査ログそのものを切っている（MtbProAuditLog 0）
    # ときは「書けなかった」ではないので断らない
    if ( defined( my $reason = $app->request('mtbpro_audit_failed') ) ) {
        my $group = group_of($id) || '';
        if ( audit_required($group) ) {
            return $app->error(
                "The audit log could not be written, so this endpoint ($id, group '$group') is refused. Ask the server administrator to check the database and the system log ($reason).",
                500
            );
        }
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
    my $user = $app->user;
    my @items = map { item_of( $_, $user ) } ( map { @{ $_->{endpoints} } } @GROUPS ), sort keys %ALWAYS;
    my $p = plugin();
    require MtbPro::DataAPI::Directory;
    require MtbPro::DataAPI::Access;
    +{  # 入っている MtbPro の版（拡張 mtb-pro の requires.mtPlugin.version と比べる）
        version      => $p ? $p->version : undef,
        # 呼んだ人（usable の判定はこの人について）
        you          => +{ name => $user ? $user->name : undef, superuser => $user && $user->is_superuser ? \1 : \0 },
        enterprise   => MtbPro::DataAPI::Directory::enterprise() ? \1 : \0,
        ldapSync     => MtbPro::DataAPI::Directory::ldap_sync() ? \1 : \0,
        usableCount  => scalar( grep { ${ $_->{usable} } } @items ),
        restricted   => $restricted ? \1 : \0,
        fileUpload   => MtbPro::Util::switch_state('file_upload')->{enabled} ? \1 : \0,
        objectSync   => MtbPro::Util::switch_state('object_sync')->{enabled} ? \1 : \0,
        # Webサービスパスワードの発行（環境変数 MTBPRO_ENABLE_API_PASSWORD_ISSUE=1 のときだけ。既定 OFF）
        apiPasswordIssue => MtbPro::DataAPI::Access::api_password_issue_enabled() ? \1 : \0,
        # 使えるユーザーを絞っているか、呼んだ人が使えるか（名簿そのものは出さない）
        usersRestricted => users_restricted() ? \1 : \0,
        allowAll        => MtbPro::Util::allow_all() ? \1 : \0,
        youAreAllowed   => user_allowed( $app->user ) ? \1 : \0,
        # どこで決まっているか（forcedBy: config ならインフラが mt-config.cgi か環境変数で強制。null なら管理画面の設定）
        switches     => [
            map {
                my $st = MtbPro::Util::switch_state($_);
                +{  id        => $_,
                    directive => $MtbPro::Util::SWITCHES{$_}{directive},
                    enabled   => $st->{enabled} ? \1 : \0,
                    forcedBy  => $st->{forcedBy},
                };
            } qw(file_upload object_sync)
        ],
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
    # 画面のチェックは効いている状態をそのまま出す（一度も保存していなければ何も許可していないので、何もチェックしない）
    my %checked = map { $_ => 1 } @{ $saved || [] };
    my $r       = restricted();
    my %rec     = map { $_ => 1 } recommended_endpoints();

    require MtbPro::OpenAPI;
    my $h = sub { MT::Util::encode_html( $_[0] ) };
    require MtbPro::Util;
    my $out = MtbPro::Util::allow_all()
        ? qq{<div class="alert alert-warning"><__trans phrase="MtbProAllowAll is on in mt-config.cgi (or the environment): everything in MtbPro is allowed, whatever is set on this screen. It is meant for testing; ask the server administrator to remove it for real use."></div>\n}
        : '';
    $out .= qq{<h4 class="mt-1 mb-1"><__trans phrase="Switches"></h4>\n<p class="text-muted"><__trans phrase="Important switches. The server administrator can force them in mt-config.cgi (or the environment); a forced switch cannot be changed here. Otherwise a system administrator decides here. Both are off by default and neither can be changed through the Data API."></p>\n<div class="form-group">\n};
    my %switch_label = (
        file_upload => 'Allow file writing (theme files, site files, asset files)',
        object_sync => 'Allow migration writing (objects sync: writes with IDs and dates kept, bypassing publishing)',
    );
    for my $name (qw(file_upload object_sync)) {
        my $sw = $MtbPro::Util::SWITCHES{$name};
        my $st = MtbPro::Util::switch_state($name);
        my $forced = $st->{forcedBy} ? 1 : 0;
        # 強制されているときは disabled（送られない）。システム管理者の値は hidden で持ち回り、保存しても消さない
        # （強制は上書きであって消去ではない。強制が外れたら、システム管理者が決めていた値に戻る）
        my $admin_value = ( ( $plugin->get_config_hash('system') || {} )->{ $sw->{setting} } ) ? 1 : 0;
        $out .= qq{<input type="hidden" name="$sw->{setting}" value="1">\n} if $forced && $admin_value;
        $out .= sprintf
            qq{<div class="form-check"><input type="checkbox" class="form-check-input" id="mtbpro-sw-%s" name="%s" value="1"%s%s><label class="form-check-label" style="font-weight:normal" for="mtbpro-sw-%s"><__trans phrase="%s"> <code>%s</code></label>%s</div>\n},
            $name, $sw->{setting}, $st->{enabled} ? ' checked="checked"' : '', $forced ? ' disabled="disabled"' : '',
            $name, $switch_label{$name}, $sw->{directive},
            $forced ? qq{<div class="text-muted small"><__trans phrase="Fixed by [_1] in mt-config.cgi (or the environment). Ask the server administrator to change it." params="$sw->{directive}"></div>} : '';
    }
    $out .= "</div>\n";

    # 使えるユーザー
    my $cfg   = _config();
    my $all   = $cfg->{all_users} // 1;
    my %ids   = map { $_ => 1 } @{ $cfg->{allowed_user_ids} || [] };
    my @lines = _user_lines( $cfg->{allowed_users} );
    my $list  = '';
    for my $n (@lines) {
        my $u = MT->model('author')->load( { name => $n, type => 1 } );
        $list .= $u && $ids{ $u->id }
            ? sprintf( qq{<li>%s <span class="text-muted">(ID %d)</span></li>}, $h->($n), $u->id )
            : sprintf( qq{<li class="text-danger">%s <__trans phrase="(user not found; this line lets nobody in)"></li>}, $h->($n) );
    }
    $out .= qq{<h4 class="mt-3 mb-1"><__trans phrase="Users"></h4>\n<p class="text-muted"><__trans phrase="MtbPro includes dangerous operations. Limit it to the people who build the site. The audit log and the endpoint policy stay readable by everyone who can read them now."></p>\n};
    $out .= sprintf qq{<div class="form-check"><input type="checkbox" class="form-check-input" id="mtbpro-all-users" name="all_users" value="1" onchange="mtbproUsersToggle()"%s><label class="form-check-label" style="font-weight:normal" for="mtbpro-all-users"><__trans phrase="Allow all users (no limit)"></label></div>\n},
        $all ? ' checked="checked"' : '';
    $out .= sprintf qq{<div id="mtbpro-users"%s><label for="mtbpro-allowed-users" class="mt-2"><__trans phrase="Sign-in names of the users allowed to use MtbPro (one per line)"></label><textarea class="form-control" id="mtbpro-allowed-users" name="allowed_users" rows="5">%s</textarea>%s</div>\n},
        $all ? ' style="display:none"' : '', $h->( join "\n", @lines ), $list ? qq{<ul class="mt-2 mb-0">$list</ul>} : '';
    $out .= <<HTML;
<p><__trans phrase="Choose which MtbPro endpoints the Data API answers. Nothing is allowed until you choose (safe by default): allow only what you use. You can also allow everything while building the site and narrow it down before it goes into operation. This can only be changed here, not through the Data API."></p>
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
function mtbproUsersToggle() {
  document.getElementById('mtbpro-users').style.display = document.getElementById('mtbpro-all-users').checked ? 'none' : '';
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
