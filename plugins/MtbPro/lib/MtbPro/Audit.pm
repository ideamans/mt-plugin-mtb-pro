package MtbPro::Audit;

# Data API の呼び出しを監査ログに残す。
#
# Data API は全エンドポイントの実行の前後で pre_run_data_api.<ID> と
# post_run_data_api.<ID> を呼ぶ。ID を付けない名前で登録すると全 ID で
# 呼ばれるので、本体・このプラグイン・他のプラグインのどのエンドポイントも
# ここを通る。
#
# **実行の前に1件書き、後で結果を書き足す。** ハンドラが die すると後ろの
# コールバックは呼ばれないので、前で書いておかないと「途中で落ちた操作」が
# 跡形もなく消える。そういう行は status 0 のまま残る。
#
# 捕まえられないのは、本体がハンドラに入る前に断るもの（存在しない
# エンドポイント・サインインが要るのに無い・サイトの Data API が無効）。
# これらは Web サーバのアクセスログに頼る。

use strict;
use warnings;

use Digest::SHA ();
use MT::Log;
use MT::Util ();
use MT::Util::Encode ();
use Time::HiRes ();

my %WRITE = map { $_ => 1 } qw(POST PUT DELETE PATCH);

# 値を伏せるパラメータ名。サインインのパスワード、トークン、セッション、認証のヘッダを本文で送ったもの。
# JSON の値（user={"password":…} や users=[{"password":…}]）の中のキーにも効かせる。
my $SECRET = qr/pass(?:word|wd)?|secret|token|session|credential|api_?key|authorization/i;

# 監査ログに入れても意味のない、Data API の制御用パラメータ。
my %NOISE = map { $_ => 1 } qw(__method suppressResponseCodes);

sub _enabled_for {
    my ( $app, $endpoint ) = @_;
    my $cfg = MT->config;
    return 0 unless $cfg->MtbProAuditLog;
    my $method = uc( $endpoint->{verb} || $app->request_method || 'GET' );
    return 1 if $WRITE{$method};
    # 監査ログの閲覧そのものは、読み取りを記録しない設定でも残す。
    return 1 if ( $endpoint->{id} || '' ) =~ /\A(?:list_audit_logs|get_audit_log)\z/;
    $cfg->MtbProAuditReads ? 1 : 0;
}

sub pre_run {
    my ( $cb, $app, $endpoint ) = @_;
    return 1 unless _enabled_for( $app, $endpoint );

    my $log = eval {
        my $user  = $app->user;
        my $model = MT->model('mtbpro_audit') or return;
        my $obj   = $model->new;
        $obj->blog_id( $app->blog ? $app->blog->id : undef );
        if ( $user && !$user->is_anonymous ) {
            $obj->author_id( $user->id );
            $obj->author_name( $user->name );
        }
        # created_on は自分で入れる。MT の audit に任せると、サイトに属する行は
        # サイトの時差で、属さない行（サインインなど）はサーバの時刻で入り、
        # 9時間ずれた行が混ざる（実際にそうなった）。監査ログは UTC に揃える。
        $obj->created_on( utc_ts(time) );
        $obj->endpoint_id( $endpoint->{id} );
        $obj->method( uc( $endpoint->{verb} || $app->request_method || '' ) );
        $obj->path( _path($app) );
        my ( $params, $files ) = _params($app);
        $obj->params( MT::Util::to_json($params) );
        $obj->files( @$files ? MT::Util::to_json($files) : undef );
        $obj->status(0);
        $obj->ip( substr( $app->remote_ip || '', 0, 50 ) );
        $obj->user_agent( substr( $app->get_header('User-Agent') || '', 0, 255 ) );
        $obj->note( _note($app) );
        $obj->save or die $obj->errstr;
        $obj;
    };
    if ($@) {
        # 監査ログが書けなくても操作は止めない（止めると MT が使えなくなる）。
        # ただし黙らない。システムログに残す。
        _warn( $app, "Could not write the Data API audit log: $@" );
        return 1;
    }
    $app->request( 'mtbpro_audit', { log => $log, started => Time::HiRes::time() } ) if $log;
    1;
}

sub post_run {
    my ( $cb, $app, $endpoint, $response ) = @_;
    my $ctx = $app->request('mtbpro_audit') or return 1;
    my $log = $ctx->{log} or return 1;
    $app->request( 'mtbpro_audit', undef );

    eval {
        my $error = $app->request('data_api_error_detail');
        if ( defined $response && !$error ) {
            $log->status(200);
            $log->result_ref( _result($response) );
        }
        else {
            my $code = $error && $error->{code} ? $error->{code} : 500;
            $log->status($code);
            my $message = $error && $error->{message} ? $error->{message} : ( $app->errstr || '' );
            $log->error_message( substr( $message, 0, 2000 ) );
        }
        $log->duration_ms( int( ( Time::HiRes::time() - $ctx->{started} ) * 1000 ) );
        $log->save or die $log->errstr;
    };
    _warn( $app, "Could not update the Data API audit log: $@" ) if $@;
    1;
}

sub _path {
    my ($app) = @_;
    my $path = $app->path_info || '';
    $path = "/$path" unless $path =~ m{\A/};
    my @query;
    if ( my $qs = $ENV{QUERY_STRING} || ( $app->{query} && eval { $app->{query}->env->{QUERY_STRING} } ) ) {
        # 名前が秘密に当たる値は伏せる（?accessToken=… のような送り方もありうる）
        $qs = join '&', map { my ( $k, $v ) = split /=/, $_, 2; defined $v && $k =~ $SECRET ? "$k=[redacted]" : $_ } split /&/, $qs;
        push @query, $qs;
    }
    substr( $path . ( @query ? '?' . join( '&', @query ) : '' ), 0, 2000 );
}

# パラメータを記録できる形にする。ルートのパラメータ（site_id など）も
# 含めて全部を名前順に並べる。秘密は伏せ、ファイルは中身を残さない。
sub _params {
    my ($app) = @_;
    my $limit = MT->config->MtbProAuditValueLimit || 2000;
    my ( %params, @files );
    my %seen;
    for my $name ( grep { !$seen{$_}++ } $app->multi_param ) {
        next if $NOISE{$name};
        my @values = $app->multi_param($name);
        my @out;
        for my $v (@values) {
            if ( ref $v && eval { $v->can('fileno') || ref($v) =~ /Fh|Upload|GLOB/ } ) {
                push @files, _file_info( $app, $name, $v );
                push @out, '[file]';
                next;
            }
            if ( $name =~ $SECRET ) {
                push @out, '[redacted]';
                next;
            }
            push @out, _truncate( _redact_json( defined $v ? "$v" : '' ), $limit );
        }
        $params{$name} = @out == 1 ? $out[0] : \@out;
    }
    ( \%params, \@files );
}

# JSON に読める値は、中のキーで秘密を伏せて書き直す（読めなければそのまま）
sub _redact_json {
    my ($v) = @_;
    return $v unless $v =~ /\A\s*[\[{]/;
    my $data = eval { MT::Util::from_json($v) };
    return $v unless ref $data;
    my $hit = _walk($data);
    $hit ? MT::Util::to_json( $data, { canonical => 1 } ) : $v;
}

sub _walk {
    my ($d) = @_;
    my $hit = 0;
    if ( ref $d eq 'HASH' ) {
        for my $k ( keys %$d ) {
            if ( $k =~ $SECRET && defined $d->{$k} && !ref $d->{$k} ) { $d->{$k} = '[redacted]'; $hit = 1; }
            else { $hit = 1 if _walk( $d->{$k} ); }
        }
    }
    elsif ( ref $d eq 'ARRAY' ) {
        _walk($_) and $hit = 1 for @$d;
    }
    $hit;
}

sub _file_info {
    my ( $app, $name, $fh ) = @_;
    my %info = ( param => $name, fileName => "$fh" );
    eval {
        my $pos = tell $fh;
        seek $fh, 0, 0;
        my $sha = Digest::SHA->new(256);
        $sha->addfile($fh);
        $info{sha256} = $sha->hexdigest;
        $info{bytes} = tell $fh;
        seek $fh, ( $pos > 0 ? $pos : 0 ), 0;    # ハンドラが先頭から読めるように戻す
    };
    \%info;
}

sub _truncate {
    my ( $v, $limit ) = @_;
    return $v if length $v <= $limit;
    my $digest = Digest::SHA::sha256_hex( MT::Util::Encode::encode_utf8($v) );
    substr( $v, 0, $limit ) . sprintf( '... [truncated: %d chars, sha256=%s]', length $v, $digest );
}

# 結果のリソースを「種類:ID」で残す（何が作られた・変わったかを追うため）。
sub _result {
    my ($response) = @_;
    if ( UNIVERSAL::isa( $response, 'MT::Object' ) ) {
        my $type = $response->can('class') && $response->class ? $response->class : $response->datasource;
        return "$type:" . ( defined $response->id ? $response->id : '' );
    }
    if ( ref $response eq 'HASH' ) {
        return 'items:' . scalar @{ $response->{items} } if ref $response->{items} eq 'ARRAY';
        return 'id:' . $response->{id} if defined $response->{id} && !ref $response->{id};
    }
    undef;
}

# mtb は X-MTB-Audit-Note に作業の説明を入れて送る。ヘッダは ASCII しか
# 通らないので、UTF-8 をパーセントエンコードしたものを戻す。
sub _note {
    my ($app) = @_;
    my $raw = $app->get_header('X-MTB-Audit-Note');
    return undef unless defined $raw && length $raw;
    ( my $note = $raw ) =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/eg;
    $note = MT::Util::Encode::decode_utf8($note);
    substr( $note, 0, 255 );
}

# 監査ログの時刻（created_on）は UTC の YYYYMMDDhhmmss。
sub utc_ts {
    my ($epoch) = @_;
    my @t = gmtime($epoch);
    sprintf( '%04d%02d%02d%02d%02d%02d', $t[5] + 1900, $t[4] + 1, @t[ 3, 2, 1, 0 ] );
}

# 2026-10-25 / 2026-10-25T09:00 / 2026-10-25T09:00:00+09:00 / ...Z を epoch に。
# 時差の無いものは $default_offset 時間（省略時は 0 = UTC）の時刻として扱う。
# 読めなければ undef。
sub parse_iso {
    my ( $v, $default_offset ) = @_;
    return undef unless defined $v;
    my ( $y, $m, $d, $H, $M, $S, $tz ) = $v =~ m{
        \A\s*(\d{4})-(\d{2})-(\d{2})
        (?:[T\s](\d{2}):(\d{2})(?::(\d{2}))?)?
        \s*(Z|[+-]\d{2}:?\d{2})?\s*\z
    }x or return undef;
    require Time::Local;
    my $epoch = eval { Time::Local::timegm( $S || 0, $M || 0, $H || 0, $d, $m - 1, $y ) };
    return undef unless defined $epoch;
    if ( $tz && $tz ne 'Z' ) {
        my ( $sign, $th, $tm ) = $tz =~ /\A([+-])(\d{2}):?(\d{2})\z/;
        my $offset = ( $th * 3600 + $tm * 60 ) * ( $sign eq '+' ? 1 : -1 );
        $epoch -= $offset;
    }
    elsif ( !$tz && $default_offset ) {
        $epoch -= int( $default_offset * 3600 );
    }
    $epoch;
}

sub utc_iso {
    my ($ts) = @_;
    return undef unless defined $ts && $ts =~ /\A(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})\z/;
    "$1-$2-$3T$4:$5:$6Z";
}

sub _warn {
    my ( $app, $message ) = @_;
    eval {
        $app->log(
            {   message  => substr( $message, 0, 1000 ),
                level    => MT::Log::WARNING(),
                class    => 'system',
                category => 'mtbpro_audit',
            }
        );
    };
}

# 定期タスク。保持期間を過ぎたものだけを消す（0 なら消さない）。
sub purge {
    my $days = MT->config->MtbProAuditRetentionDays;
    return 0 unless $days && $days =~ /\A\d+\z/ && $days > 0;
    my $model = MT->model('mtbpro_audit') or return 0;
    my $ts = utc_ts( time - $days * 86400 );    # created_on は UTC
    my $count = $model->count( { created_on => { '<' => $ts } } );
    $model->remove( { created_on => { '<' => $ts } }, { nofetch => 1 } ) if $count;
    $count;
}

1;
