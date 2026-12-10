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
use Encode ();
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

# 読み取りでも必ず残すもの。監査ログの閲覧そのもの（だれが跡を見たか）と、利用者の全員を書き出す・
# 利用者の管理の設定を読む口（読み取りだが中身が機微。MtbProAuditReads が 0 でも残す。2026-12 のレビューの L3）
my %ALWAYS_AUDIT = map { $_ => 1 } qw(list_audit_logs get_audit_log export_users_bulk get_directory);

sub _enabled_for {
    my ( $app, $endpoint ) = @_;
    my $cfg = MT->config;
    return 0 unless $cfg->MtbProAuditLog;
    my $method = uc( $endpoint->{verb} || $app->request_method || 'GET' );
    return 1 if $WRITE{$method};
    return 1 if $ALWAYS_AUDIT{ $endpoint->{id} || '' };
    $cfg->MtbProAuditReads ? 1 : 0;
}

sub pre_run {
    my ( $cb, $app, $endpoint ) = @_;
    return 1 unless _enabled_for( $app, $endpoint );

    # 書き込みは2回まで試す。1回目は全部の項目、だめなら最小限の項目（だれが・どれを・いつ）と失敗の理由だけ。
    # 送り手が決められる値（User-Agent・X-MTB-Audit-Note・パラメータ）で INSERT を失敗させて、跡を残さずに
    # 操作する（D-M2）ことを防ぐ。値は _clean で直してから入れるが、それでも落ちたときの備え。
    # die は使わず、失敗は ( undef, 理由 ) で返す（本体やテストの $SIG{__DIE__} を鳴らさないため）。eval は思わぬ例外の備え
    my $bmp = _bmp_only();
    my ( $log, $first ) = eval { _save_full( $app, $endpoint, $bmp ) };
    $first = $@ || $first unless $log;
    if ( !$log ) {
        my ( $min, $second ) = eval { _save_minimal( $app, $endpoint, $first ) };
        $second = $@ || $second unless $min;
        unless ($min) {
            # 監査ログがまったく書けない。危ない段（files・access・migration）は関所（Policy::run）が
            # MtbProAuditRequiredGroups に従って断る。ほかは止めない（止めると MT が使えなくなる）。
            # どちらにしても黙らない。システムログに残す。
            my $reason = _reason( $second || $first );
            $app->request( 'mtbpro_audit_failed', $reason );
            _warn( $app, "Could not write the Data API audit log: $reason" );
            return 1;
        }
        $log = $min;
        _warn( $app, 'Could not write the full Data API audit log; wrote a minimal row instead: ' . _reason($first) );
    }
    $app->request( 'mtbpro_audit', { log => $log, started => Time::HiRes::time(), bmp => $bmp } ) if $log;
    1;
}

sub _base_row {
    my ( $app, $endpoint, $bmp ) = @_;
    my $user  = $app->user;
    my $model = MT->model('mtbpro_audit') or return;
    my $obj   = $model->new;
    $obj->blog_id( $app->blog ? $app->blog->id : undef );
    if ( $user && !$user->is_anonymous ) {
        $obj->author_id( $user->id );
        $obj->author_name( _clean( $user->name, 255, $bmp ) );
    }
    # created_on は自分で入れる。MT の audit に任せると、サイトに属する行は
    # サイトの時差で、属さない行（サインインなど）はサーバの時刻で入り、
    # 9時間ずれた行が混ざる（実際にそうなった）。監査ログは UTC に揃える。
    $obj->created_on( utc_ts(time) );
    $obj->endpoint_id( _clean( $endpoint->{id}, 100, 1 ) );
    $obj->method( _clean( uc( $endpoint->{verb} || $app->request_method || '' ), 10, 1 ) );
    $obj->status(0);
    $obj;
}

sub _save_full {
    my ( $app, $endpoint, $bmp ) = @_;
    my $obj = _base_row( $app, $endpoint, $bmp ) or return ( undef, 'mtbpro_audit is not registered' );
    $obj->path( _clean( _path($app), undef, $bmp ) );
    my ( $params, $files ) = _params( $app, $bmp );
    $obj->params( MT::Util::to_json($params) );
    $obj->files( @$files ? MT::Util::to_json($files) : undef );
    $obj->ip( _clean( $app->remote_ip, 50, 1 ) );
    # ヘッダから来る値は、送り手が自由に決められる。不正な UTF-8 と4バイトの文字は U+FFFD にし、列の長さで切る
    $obj->user_agent( _clean( scalar $app->get_header('User-Agent'), 255, 1 ) );
    $obj->note( _note($app) );
    $obj->save or return ( undef, $obj->errstr || 'save failed' );
    $obj;
}

sub _save_minimal {
    my ( $app, $endpoint, $reason ) = @_;
    my $obj = _base_row( $app, $endpoint, 1 ) or return ( undef, 'mtbpro_audit is not registered' );
    $obj->note( _clean( 'audit write failed: ' . _reason($reason), 255, 1 ) );
    $obj->save or return ( undef, $obj->errstr || 'save failed' );
    $obj;
}

sub _reason {
    my ($e) = @_;
    $e = defined $e ? "$e" : 'unknown error';
    $e =~ s/\s+/ /g;
    $e =~ s/\A\s+|\s+\z//g;
    _clean( $e, 200, 1 );
}

# DB に入れられる文字だけにする。
#   - 文字列になっていない（バイト列の）ものは UTF-8 として読み、不正な並びは U+FFFD にする
#   - $bmp が真なら、4バイトの文字（U+10000 以上）とサロゲートを U+FFFD にする（MySQL の utf8mb3 は入らず、INSERT ごと落ちる）
#   - NUL と制御文字（改行・タブを除く）は消す
#   - $max があれば、その文字数で切る（列の大きさ）
sub _clean {
    my ( $v, $max, $bmp ) = @_;
    return undef unless defined $v;
    $v = "$v";
    unless ( Encode::is_utf8($v) ) {
        $v = Encode::decode( 'UTF-8', $v, Encode::FB_DEFAULT() );
    }
    $v =~ s/[\x{D800}-\x{DFFF}]/\x{FFFD}/g;
    $v =~ s/[^\x{0000}-\x{FFFF}]/\x{FFFD}/g if $bmp;
    $v =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
    $v = substr( $v, 0, $max ) if defined $max && length $v > $max;
    $v;
}

# 4バイトの文字を落とすか。MySQL の接続が utf8mb4 だと分かるときだけ残す（それ以外は安全側で落とす）。
# 表だけが utf8mb3 のまま、ということもありうるが、そのときは最小限の行に落ちる（pre_run）。
sub _bmp_only {
    my $set = eval {
        my $driver = MT::Object->driver;
        my $dbh    = $driver->rw_handle;
        return 'not-mysql' unless ( $dbh->{Driver}{Name} || '' ) eq 'mysql';
        $dbh->{private_set_names} || '';
    };
    return 1 unless defined $set;
    return 0 if $set eq 'not-mysql' || $set eq 'utf8mb4';
    1;
}

sub post_run {
    my ( $cb, $app, $endpoint, $response ) = @_;
    my $ctx = $app->request('mtbpro_audit') or return 1;
    my $log = $ctx->{log} or return 1;
    $app->request( 'mtbpro_audit', undef );
    my $bmp = $ctx->{bmp};

    my ( $status, $message, $result );
    eval {
        my $error = $app->request('data_api_error_detail');
        if ( defined $response && !$error ) {
            $status = 200;
            $result = _result($response);
        }
        else {
            $status = $error && $error->{code} ? $error->{code} : 500;
            $message = $error && $error->{message} ? $error->{message} : ( $app->errstr || '' );
        }
    };
    $status ||= 500;
    my $duration = int( ( Time::HiRes::time() - $ctx->{started} ) * 1000 );

    my $ok = eval {
        $log->status($status);
        $log->result_ref( _clean( $result, 255, $bmp ) ) if defined $result;
        $log->error_message( _clean( $message, 2000, $bmp ) ) if defined $message;
        $log->duration_ms($duration);
        $log->save;
    };
    unless ($ok) {
        my $first = $@ || $log->errstr || 'save failed';
        # 結果の文で落ちたなら、文を外してステータスと時間だけでも書く（status 0 のまま残さない）
        my $retry = eval {
            $log->result_ref(undef);
            $log->error_message( _clean( 'audit update failed: ' . _reason($first), 2000, 1 ) );
            $log->save;
        };
        _warn( $app, 'Could not update the Data API audit log: ' . _reason( $retry ? $first : ( $@ || $log->errstr || $first ) ) );
    }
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
    my ( $app, $bmp ) = @_;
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
            push @out, _truncate( _clean( _redact_json( defined $v ? "$v" : '' ), undef, $bmp ), $limit );
        }
        $params{ _clean( $name, 255, $bmp ) } = @out == 1 ? $out[0] : \@out;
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
    $raw = "$raw";
    $raw =~ s/[^\x00-\xff]//g;    # 文字列として来たときも、パーセントエンコードを戻す前はバイトだけ
    ( my $note = $raw ) =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/eg;
    # 不正な UTF-8 と4バイトの文字は U+FFFD にし、列（varchar 255）の長さで切る
    _clean( Encode::decode( 'UTF-8', $note, Encode::FB_DEFAULT() ), 255, 1 );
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
