package MtbPro::DataAPI::Theme;

# テーマをサーバに置く口と、テーマ書き出しの設定。
#
# 標準の /themes は一覧・取得・削除・適用・書き出しだけで、テーマを MT に
# 入れる手段が無い（サーバのファイルシステムか管理画面しかない）。ここでは
# ThemesDirectory の下へ1ファイルずつ書く。mtb の --dir がディレクトリを
# 階層ごと写しながら1ファイルずつ送るので、まとめて送る口は要らない。
#
# 書き出しの設定（静的ファイルの対象フォルダなど）は管理画面の書き出し画面で
# しか保存できず、保存しないまま書き出すと success なのに空のテーマができる。
# しかもテーマを適用するたびに消える（apply が theme_export_settings を undef にする）。

use strict;
use warnings;

use File::Spec;
use MT::Log;
use MtbPro::Util qw(require_file_upload safe_relative_dir deny_executable write_upload bool);

# テーマの ID は ThemesDirectory の下のディレクトリ名になる。
sub _theme_id {
    my ($app) = @_;
    my $id = $app->param('theme_id');
    return $app->error( "Invalid theme id: " . ( defined $id ? $id : '' ), 400 )
        unless defined $id && $id =~ /\A[A-Za-z0-9][\w\-.]*\z/;
    $id;
}

# 書き込み先のテーマディレクトリ。既にそのテーマがある場所を優先し、
# 無ければ書き込める ThemesDirectory のうち最初のもの。MT は
# ThemesDirectory からしかテーマを読まない（UserThemesDirectory は読み込みに
# 使われない）ので、そちらには書かない。
sub _theme_base {
    my ( $app, $theme_id ) = @_;
    my @dirs = grep { defined && length } MT->config('ThemesDirectory');
    @dirs = map { File::Spec->file_name_is_absolute($_) ? $_ : File::Spec->catdir( MT->instance->mt_dir, $_ ) } @dirs;
    for my $base (@dirs) {
        return $base if -d File::Spec->catdir( $base, $theme_id );
    }
    for my $base (@dirs) {
        return $base if -d $base && -w $base;
    }
    $app->error( 'No writable ThemesDirectory.', 500 );
}

sub upload_file {
    my ( $app, $endpoint ) = @_;
    require_file_upload($app) or return;
    my $theme_id = _theme_id($app)                         or return;
    my $dirs     = safe_relative_dir( $app, scalar $app->param('path') ) or return;
    my $base     = _theme_base( $app, $theme_id )          or return;

    my $overwrite = bool( scalar $app->param('overwrite') );
    $overwrite = 1 unless defined $overwrite;    # 既定で上書き（--dir のやり直しを安全にする）

    my $result = write_upload(
        $app,
        base      => File::Spec->catdir( $base, $theme_id ),
        dirs      => $dirs,
        overwrite => $overwrite,
        check     => \&deny_executable,
    ) or return;

    $app->log(
        {   message  => sprintf( "Theme file '%s' uploaded to theme '%s' by '%s'", $result->{path}, $theme_id, $app->user->name ),
            level    => MT::Log::INFO(),
            class    => 'theme',
            category => 'edit',
        }
    );
    +{ themeId => $theme_id, %$result };
}

sub _site {
    my ($app) = @_;
    my $site = $app->blog;
    return $app->error( 'Site not found', 404 ) unless $site && $site->id;
    $site;
}

sub _can_export {
    my ($app) = @_;
    return 1 if $app->user->is_superuser || $app->can_do('do_export_theme') || $app->can_do('export_theme');
    $app->error( 'Do not have permission to change the theme export settings.', 403 );
}

# 書き出し設定を、MT の保存形式（エクスポーター ID → パラメータ → 値の配列）と、
# よく使う静的ファイルのフォルダだけを取り出した形の両方で返す。
sub _settings_resource {
    my ($site) = @_;
    my $settings = $site->theme_export_settings || {};
    my $dirs = MT::Theme::StaticFiles::export( undef, $site, $settings->{blog_static_files} ) || [];
    +{  siteId            => $site->id,
        staticDirectories => $dirs,
        settings          => $settings,
        exporters         => _exporters(),
    };
}

# テーマ自身の情報（core）のパラメータ。本体の書き出し（MT::CMS::Theme::do_export）が保存するものと同じ
our @CORE_PARAMS = qw(
    theme_name theme_id theme_author_name theme_author_link
    theme_version theme_class description include
    output include_all
);

sub _exporters {
    my $hdlrs = MT->registry('theme_element_handlers') || {};
    my @out;
    for my $id ( sort keys %$hdlrs ) {
        my $exporter = $hdlrs->{$id}{exporter} or next;
        my $params = $exporter->{params};
        $params = [ grep {defined} ( ref $params ? @$params : $params ) ];
        push @out, { id => $id, label => _label( $hdlrs->{$id}{label} ), params => $params };
    }
    \@out;
}

sub _label {
    my ($label) = @_;
    return ref $label eq 'CODE' ? $label->() : ( defined $label ? "$label" : '' );
}

sub get_export_settings {
    my ( $app, $endpoint ) = @_;
    my $site = _site($app) or return;
    _can_export($app) or return;
    require MT::Theme::StaticFiles;
    _settings_resource($site);
}

# staticDirectories（フォルダ名の配列）か settings（MT の保存形式）を受け取る。
# settings はエクスポーター単位で上書きする（書かなかったエクスポーターは残す）。
sub update_export_settings {
    my ( $app, $endpoint ) = @_;
    my $site = _site($app) or return;
    _can_export($app) or return;
    require MT::Theme::StaticFiles;

    my $settings = $site->theme_export_settings || {};

    if ( defined( my $raw = $app->param('settings') ) ) {
        my $given = eval { $app->current_format->{unserialize}->($raw) };
        return $app->error( 'A parameter "settings" is invalid.', 400 ) unless ref $given eq 'HASH';
        my %known = map { $_->{id} => $_ } @{ _exporters() };
        # 値は検査してから入れる。ここで入れた値は、テーマの書き出しで本体が
        # load({ id => $setting->{template_set_export_ids} }) のようにそのまま条件に使う。
        # Data::ObjectDriver は条件のハッシュ（{ op => ..., value => ... }）の op を SQL に連結するので、
        # 値にハッシュが混ざると SQL を差し込める。値は文字列か文字列の配列だけ、パラメータ名は
        # エクスポーターが持つものだけ、*_ids は数字だけにする（管理画面の書き出し画面が送るものと同じ形）
        my %params_of = map { $_->{id} => { map { $_ => 1 } @{ $_->{params} } } } values %known;
        $params_of{core} = { map { $_ => 1 } @CORE_PARAMS };
        my %new;
        for my $id ( sort keys %$given ) {
            return $app->error( "Unknown exporter: $id", 400 ) unless $params_of{$id};
            return $app->error( "Settings for $id must be an object.", 400 ) unless ref $given->{$id} eq 'HASH';
            my %one;
            for my $param ( sort keys %{ $given->{$id} } ) {
                return $app->error(
                    "Unknown parameter for $id: $param (known: " . join( ', ', sort keys %{ $params_of{$id} } ) . ')', 400 )
                    unless $params_of{$id}{$param};
                my $v      = $given->{$id}{$param};
                my @values = ref $v eq 'ARRAY' ? @$v : ($v);
                for my $one (@values) {
                    return $app->error( "Settings for $id.$param must be a string or an array of strings.", 400 )
                        if !defined $one || ref $one;
                    return $app->error( "Settings for $id.$param must be numeric IDs: $one", 400 )
                        if $param =~ /_ids\z/ && $one !~ /\A\d+\z/;
                }
                $one{$param} = \@values;
            }
            $new{$id} = \%one;
        }
        # 全部を検査してから入れる（途中で断ったときに半端に変えない）
        $settings->{$_} = $new{$_} for keys %new;
    }

    my @dirs = $app->multi_param('staticDirectories');
    if (@dirs) {
        # JSON の配列で来たときと、繰り返しで来たときの両方を受ける。
        if ( @dirs == 1 && $dirs[0] =~ /\A\s*\[/ ) {
            my $list = eval { $app->current_format->{unserialize}->( $dirs[0] ) };
            return $app->error( 'A parameter "staticDirectories" is invalid.', 400 ) unless ref $list eq 'ARRAY';
            @dirs = @$list;
        }
        @dirs = grep { defined && length } map { split /\s*[\n,]\s*/ } @dirs;
        for (@dirs) {
            return $app->error( "Invalid folder name: $_", 400 ) unless /\A\w[\w\-.]*\z/;
        }
        # MT の書き出し画面は改行区切りの1つの文字列として持つ。
        $settings->{blog_static_files} = { static_directories => [ join "\n", @dirs ] };
    }

    $site->theme_export_settings($settings);
    $site->save
        or return $app->error( 'Failed to save theme export settings: ' . $site->errstr, 500 );
    _settings_resource($site);
}

1;
