package MtbPro::DataAPI::Access;

# Data API を使えるようにするための2つ。どちらも管理画面でしかできず、
# Data API で作ったユーザーが Data API にサインインできない原因になっていた。
#
# - Webサービスパスワードの発行（管理画面のユーザー編集の [新しいパスワードを発行]）
# - サイトの Data API の許可（サイト設定 → Webサービス）

use strict;
use warnings;

use MT::Log;
use MtbPro::Util qw(require_superuser bool);

# 既定では使えない（2026-12 のセキュリティレビュー）。サーバの環境変数 MTBPRO_ENABLE_API_PASSWORD_ISSUE=1 を
# MT のプロセスに渡したときだけ動く。管理画面の設定・mt-config.cgi・MtbProAllowAll・Data API では開けられない。
# Webサービスパスワードは Data API にサインインする鍵そのもので、発行できる人が他人になりすませるため。
#
# 開けたときの条件: 本人か、他人のプロフィールを編集できる人（管理画面と同じ）。ただしシステム管理者でない人は、
# システム管理者と無効のユーザーの分を発行できない（管理画面の条件のままだと、ユーザーの管理の権限を持つ人が
# システム管理者のパスワードを発行して、システム管理者になれてしまう）。
# 発行した値は応答で1度だけ返す。MT にも平文では残らない（ログにも書かない）。
our $ENABLE_ENV = 'MTBPRO_ENABLE_API_PASSWORD_ISSUE';

sub api_password_issue_enabled {
    my $v = $ENV{$ENABLE_ENV};
    defined $v && $v eq '1' ? 1 : 0;
}

sub require_api_password_issue {
    my ($app) = @_;
    return 1 if api_password_issue_enabled();
    $app->error(
        "Issuing Web Services Passwords is disabled. The server administrator can turn it on by setting the environment variable $ENABLE_ENV=1 for the MT process; it cannot be turned on in the admin screen or through the Data API.",
        403
    );
}

# 相手がシステム管理者か。is_superuser に加えて、保存されたシステムの権限（administer）も直接見る
# （is_superuser はキャッシュを持ち、テストでは差し替えられる。どちらかが真ならシステム管理者として扱う）
sub _is_sysadmin {
    my ($author) = @_;
    return 1 if $author->is_superuser;
    my $perm = MT->model('permission')->load( { author_id => $author->id, blog_id => 0 } ) or return 0;
    $perm->can_administer ? 1 : 0;
}

sub issue_api_password {
    my ( $app, $endpoint ) = @_;
    require_api_password_issue($app) or return;
    my $user    = $app->user;
    my $dest_id = $app->param('user_id');
    $dest_id = $user->id if defined $dest_id && $dest_id eq 'me';
    return $app->error( 'User not found', 404 ) unless defined $dest_id && $dest_id =~ /\A\d+\z/;

    my $is_me = $user->id == $dest_id ? 1 : 0;
    return $app->error( 'Do not have permission to issue a Web Services Password for this user.', 403 )
        unless $is_me || $user->is_superuser || $user->can_do('edit_other_profile');

    my $dest = MT->model('author')->load( { id => $dest_id, type => MT::Author::AUTHOR() } )
        or return $app->error( 'User not found', 404 );

    unless ( $is_me || $user->is_superuser ) {
        return $app->error( 'Only a system administrator can issue a Web Services Password for a system administrator.', 403 )
            if _is_sysadmin($dest);
        return $app->error( 'Only a system administrator can issue a Web Services Password for a disabled user.', 403 )
            unless ( $dest->status || 0 ) == MT::Author::ACTIVE();
    }

    require MT::Util::UniqueID;
    my $password = MT::Util::UniqueID::create_api_password();
    $dest->api_password($password);
    $dest->save or return $app->error( 'Saving user failed: ' . $dest->errstr, 500 );

    $app->log(
        {   message  => sprintf( "Web Services Password issued for '%s' by '%s'", $dest->name, $user->name ),
            level    => MT::Log::INFO(),
            class    => 'author',
            category => 'edit',
        }
    );
    +{ userId => $dest->id, userName => $dest->name, apiPassword => $password };
}

sub _site {
    my ($app) = @_;
    my $site = $app->blog;
    return $app->error( 'Site not found (the system scope, site 0, is not handled here)', 404 )
        unless $site && $site->id;
    $site;
}

sub _resource {
    my ( $app, $site ) = @_;
    require MT::CMS::Blog;
    my $cfg = MT->config;
    +{  siteId   => $site->id,
        enabled  => MT::CMS::Blog::data_api_is_enabled( $app, $site->id, $site ) ? \1 : \0,
        readonly => $cfg->is_readonly('DataAPIDisableSite') ? \1 : \0,
        # システム管理者は、サイトで禁止されていても既定では使える
        superuserRespectsSetting => $cfg->SuperuserRespectsDataAPIDisableSite ? \1 : \0,
    };
}

sub get_data_api {
    my ( $app, $endpoint ) = @_;
    require_superuser($app) or return;
    my $site = _site($app) or return;
    _resource( $app, $site );
}

sub update_data_api {
    my ( $app, $endpoint ) = @_;
    require_superuser($app) or return;
    my $site = _site($app) or return;
    my $enabled = bool( scalar $app->param('enabled') );
    return $app->error( 'A parameter "enabled" (true or false) is required.', 400 ) unless defined $enabled;
    return $app->error( 'DataAPIDisableSite is fixed in mt-config.cgi and cannot be changed here.', 409 )
        if MT->config->is_readonly('DataAPIDisableSite');

    # 管理画面と同じ保存処理。サイト（0 以外）では blog の allow_data_api だけを変える。
    require MT::CMS::Blog;
    MT::CMS::Blog::save_data_api_settings( $app, $site->id, 0, $enabled );
    $site = MT->model('blog')->load( $site->id );

    $app->log(
        {   message => sprintf( "Data API %s for site '%s' (ID: %s) by '%s'",
                $enabled ? 'enabled' : 'disabled', $site->name, $site->id, $app->user->name ),
            level    => MT::Log::INFO(),
            class    => 'blog',
            category => 'edit',
            blog_id  => $site->id,
        }
    );
    _resource( $app, $site );
}

1;
