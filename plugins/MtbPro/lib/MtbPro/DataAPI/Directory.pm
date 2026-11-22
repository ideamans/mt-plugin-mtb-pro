package MtbPro::DataAPI::Directory;

# 外部ディレクトリ（LDAP）との連携。Movable Type Advanced の Enterprise.pack が要る。
#
# 本体（Enterprise.pack）にも同期のエンドポイント（users/groups synchronize）はあるが、
# 実機（MTA 9.3.0 ＋ OpenLDAP）で次のことが分かった。ここはそれを埋める。
#
# - 設定が足りないと、同期は success を返して何も変えない（LDAPUserSyncAttributes が無い）
# - グループの作成に失敗しても success を返す。失敗は MT のログにだけ残る（LDAPGroupFilter が無い）
# - 初期化で作った管理者が LDAP に結びついていないと、ユーザーの同期は 403 で止まる。
#   本体の文面は権限の問題に見える
# - LDAP でないときも 403 で、システム管理者でも同じ（ロールでは直らない）
#
# get_directory は設定を読んで、こうした落とし穴を先に知らせる。
# synchronize_directory は同期の前後を比べ、何が変わったかと、MT のログにだけ残った
# 失敗を返す。

use strict;
use warnings;

use MT::Log;
use MtbPro::Util qw(require_superuser bool);

sub enterprise { MT->component('enterprise') ? 1 : 0 }

sub require_enterprise {
    my ($app) = @_;
    return 1 if enterprise();
    $app->error(
        'This needs Enterprise.pack (Movable Type Advanced). It is not installed on this Movable Type.',
        409
    );
}

sub _ldap_auth { ( MT->config->AuthenticationModule || 'MT' ) =~ /\ALDAP\b/ ? 1 : 0 }

# Enterprise.pack の設定は、LDAP でないときは常に偽を返す
sub _eum { enterprise() && _ldap_auth() && MT->config->ExternalUserManagement  ? 1 : 0 }
# LDAP の同期ができる設定か（endpointPolicy の ldapSync・前提の ldap）
sub ldap_sync { _eum() }
sub _egm { enterprise() && _ldap_auth() && MT->config->ExternalGroupManagement ? 1 : 0 }

sub _has_attr {
    my ( $directive, $attr ) = @_;
    my $v = MT->config->$directive;
    return 0 unless defined $v && $v =~ /\S/;
    scalar grep { lc($_) =~ /\A\s*\Q$attr\E\s*\z/ } split /,/, $v;
}

sub _superusers {
    grep { $_->is_superuser }
        MT->model('author')->load( { type => MT::Author::AUTHOR(), status => MT::Author::ACTIVE() } );
}

# LDAP の URL から資格情報を落とす（ldap://user:pass@host/... の形もありうる）
sub _safe_url {
    my ($url) = @_;
    return undef unless defined $url;
    $url =~ s{//[^/@]*@}{//***@};
    $url;
}

sub _check { my ( $id, $ok, $message ) = @_; +{ id => $id, ok => $ok ? \1 : \0, message => $message } }

sub get_directory {
    my ( $app, $endpoint ) = @_;
    require_superuser($app) or return;
    my $cfg  = MT->config;
    my $ent  = enterprise();
    my $ldap = _ldap_auth();
    my $eum  = _eum();
    my $egm  = _egm();

    my @admins = _superusers();
    my $linked = grep { defined $_->external_id && $_->external_id ne '' } @admins;

    my @checks;
    push @checks, _check( 'enterprise_pack', $ent,
        $ent
        ? 'Enterprise.pack is installed.'
        : 'Enterprise.pack is not installed. Bulk user import/export and LDAP need Movable Type Advanced.' );
    if ($ent) {
        # どちらの運用もありうるので、これは確認ではなく今の状態の説明（ok は常に真）
        push @checks, _check( 'external_user_management', 1,
            $eum
            ? 'Users are managed by LDAP. Synchronization works; bulk import/export of users does not (Movable Type refuses it under external user management).'
            : 'Users are managed by Movable Type. Bulk import/export works; synchronization needs "AuthenticationModule LDAP" and "ExternalUserManagement 1" in mt-config.cgi.'
        );
        if ($eum) {
            push @checks, _check( 'administrators_linked', @admins && $linked == @admins,
                sprintf(
                    '%d of %d active system administrators are linked to an LDAP entry (external ID). If none is, user synchronization stops, saying all administrators would be disabled.',
                    $linked, scalar @admins
                )
            );
            my @sync = grep { _has_attr( 'LDAPUserSyncAttributes', $_ ) } qw(fullname email);
            push @checks, _check( 'user_sync_attributes', scalar @sync,
                @sync
                ? 'User synchronization updates: ' . join( ', ', @sync ) . '.'
                : 'LDAPUserSyncAttributes is empty: synchronization reports success but changes no display name or email. Set it to "fullname,email".'
            );
        }
        if ($egm) {
            # 設定値は scalar で読む（未設定だと空リストになり、_check の引数がずれる。実際にずれた）
            my $filter = scalar $cfg->LDAPGroupFilter;
            push @checks, _check( 'group_attributes', scalar( $cfg->LDAPGroupIdAttribute || $cfg->LDAPGroupNameAttribute ),
                'LDAPGroupIdAttribute or LDAPGroupNameAttribute is needed for group synchronization.' );
            push @checks, _check( 'group_filter', $filter,
                $filter
                ? "Groups are searched with $filter."
                : 'LDAPGroupFilter is empty: the search also finds entries that are not groups (the container itself), and creating them fails while the API still reports success. Set it, e.g. (objectClass=groupOfNames).'
            );
            my $member = scalar $cfg->LDAPUserGroupMemberAttribute;
            push @checks, _check( 'group_members', $member,
                $member
                ? "Group members are matched by the user attribute $member."
                : 'LDAPUserGroupMemberAttribute is empty: groups are created but their members are not synchronized (Movable Type only logs a warning).'
            );
        }
    }

    my %res = (
        enterprise              => $ent ? \1 : \0,
        authenticationModule    => $cfg->AuthenticationModule || 'MT',
        externalUserManagement  => $eum ? \1 : \0,
        externalGroupManagement => $egm ? \1 : \0,
        bulkImportExport        => ( $ent && !$eum ) ? \1 : \0,
        administrators          => { total => scalar @admins, linked => $linked + 0 },
        checks                  => \@checks,
        ok                      => ( grep { !${ $_->{ok} } } @checks ) ? \0 : \1,
    );
    if ( $ent && $ldap ) {
        $res{ldap} = {
            url                    => _safe_url( scalar $cfg->LDAPAuthURL ),
            bindDn                 => scalar $cfg->LDAPAuthBindDN,
            userIdAttribute        => scalar $cfg->LDAPUserIdAttribute,
            userEmailAttribute     => scalar $cfg->LDAPUserEmailAttribute,
            userFullNameAttribute  => scalar $cfg->LDAPUserFullNameAttribute,
            userSyncAttributes     => scalar $cfg->LDAPUserSyncAttributes,
            groupSearchBase        => scalar $cfg->LDAPGroupSearchBase,
            groupFilter            => scalar $cfg->LDAPGroupFilter,
            groupIdAttribute       => scalar $cfg->LDAPGroupIdAttribute,
            groupNameAttribute     => scalar $cfg->LDAPGroupNameAttribute,
            groupFullNameAttribute => scalar $cfg->LDAPGroupFullNameAttribute,
            groupMemberAttribute   => scalar $cfg->LDAPGroupMemberAttribute,
            userGroupMemberAttribute => scalar $cfg->LDAPUserGroupMemberAttribute,
            groupSyncAttributes    => scalar $cfg->LDAPGroupSyncAttributes,
        };
        $res{test} = _test_ldap() if bool( scalar $app->param('test') );
    }
    \%res;
}

# 実際に LDAP を引いてみる。数を数えるだけで、何も変えない
sub _test_ldap {
    my %t;
    eval {
        require MT::Auth;
        my $auth = MT::Auth->_driver;
        my $ldap = $auth->ldap or die( ( $auth->errstr || 'cannot connect' ) . "\n" );
        my $uid  = $ldap->uid_attr_name;
        my $users = $ldap->search_ldap( filter => "($uid=*)", attrs => [$uid] );
        $t{users} = $users ? scalar @$users : 0;
        if ( _egm() ) {
            my $name_attr = MT->config->LDAPGroupNameAttribute || MT->config->LDAPGroupIdAttribute;
            my $groups = $auth->_search_groups( '', 0 ) || [];
            $t{groups} = scalar @$groups;
            $t{groupsWithoutName} = scalar grep { !defined $_->get_value($name_attr) || $_->get_value($name_attr) eq '' } @$groups;
        }
        $ldap->disconnect;
        $t{connected} = \1;
    };
    if ($@) {
        ( my $e = "$@" ) =~ s/\s+\z//;
        %t = ( connected => \0, error => $e );
    }
    \%t;
}

# ---- 同期 ----

sub _snapshot_users {
    my %s;
    for my $u ( MT->model('author')->load( { type => MT::Author::AUTHOR() } ) ) {
        $s{ $u->id } = {
            name        => $u->name,
            displayName => $u->nickname,
            email       => $u->email,
            status      => $u->status == MT::Author::ACTIVE() ? 'Active' : 'Disabled',
        };
    }
    \%s;
}

sub _snapshot_groups {
    my %s;
    my $model = MT->model('group') or return \%s;
    require MT::Association;
    for my $g ( $model->load ) {
        $s{ $g->id } = {
            name        => $g->name,
            displayName => $g->display_name,
            status      => $g->status == 1 ? 'Active' : 'Disabled',
            members     => MT->model('association')->count( { group_id => $g->id, type => MT::Association::USER_GROUP() } ) + 0,
        };
    }
    \%s;
}

sub _diff {
    my ( $before, $after ) = @_;
    my ( @created, @changed, @removed );
    for my $id ( sort { $a <=> $b } keys %$after ) {
        my $now = $after->{$id};
        my $was = $before->{$id};
        if ( !$was ) { push @created, { id => $id + 0, %$now }; next; }
        my %f;
        for my $k ( sort keys %$now ) {
            my ( $o, $n ) = ( $was->{$k}, $now->{$k} );
            next if ( defined $o ? $o : '' ) eq ( defined $n ? $n : '' );
            $f{$k} = { from => $o, to => $n };
        }
        push @changed, { id => $id + 0, name => $now->{name}, changes => \%f } if %f;
    }
    for my $id ( sort { $a <=> $b } keys %$before ) {
        push @removed, { id => $id + 0, name => $before->{$id}{name} } unless $after->{$id};
    }
    ( \@created, \@changed, \@removed );
}

sub _last_log_id {
    my $log = MT->model('log')->load( { class => '*' }, { sort => 'id', direction => 'descend', limit => 1 } );
    $log ? $log->id : 0;
}

# 同期のあいだに MT のログに残った警告とエラー（API の応答には出ないもの）
sub _logs_since {
    my ($mark) = @_;
    my @out;
    for my $log (
        MT->model('log')->load(
            { class => '*', id => [ $mark + 1, undef ] },
            { range_incl => { id => 1 }, sort => 'id', direction => 'ascend' }
        )
        )
    {
        next unless $log->level & ( MT::Log::WARNING() | MT::Log::ERROR() | MT::Log::SECURITY() );
        push @out, {
            level    => $log->level & MT::Log::WARNING() ? 'warning' : 'error',
            category => $log->category,
            message  => $log->message,
            ( defined $log->metadata && $log->metadata ne '' ? ( detail => $log->metadata ) : () ),
        };
    }
    \@out;
}

sub synchronize_directory {
    my ( $app, $endpoint ) = @_;
    require_superuser($app) or return;
    require_enterprise($app) or return;
    return $app->error(
        'Synchronization needs "AuthenticationModule LDAP" and "ExternalUserManagement 1" in mt-config.cgi. '
            . 'It is not a permission problem: Movable Type answers 403 to anyone when they are not set.',
        409
    ) unless _eum();

    my $users  = bool( scalar $app->param('users') );
    my $groups = bool( scalar $app->param('groups') );
    $users  = 1 unless defined $users;
    $groups = _egm() unless defined $groups;
    return $app->error( 'Group synchronization needs "ExternalGroupManagement 1" in mt-config.cgi.', 409 )
        if $groups && !_egm();
    return $app->error( 'Nothing to synchronize (users and groups are both false).', 400 ) unless $users || $groups;

    my $mark = _last_log_id();
    my ( $bu, $bg ) = ( _snapshot_users(), _snapshot_groups() );
    require MT::Auth;
    my %res;

    if ($users) {
        my $ret = MT::Auth->synchronize_author;
        if ( defined $ret && $ret == -1 ) {
            return $app->error(
                'User synchronization stopped: no active system administrator was found in LDAP, and Movable Type refuses to disable them all. '
                    . 'Link the administrators to their LDAP entries (external ID) first; GET /directory shows how many are linked.',
                409
            );
        }
        $res{users}{status} = defined $ret ? 'success' : 'failed';
        $res{users}{error} = MT::Auth->errstr if !defined $ret && MT::Auth->errstr;
    }
    if ($groups) {
        my $ret = MT::Auth->synchronize_group;
        $res{groups}{status} = defined $ret ? 'success' : 'failed';
        $res{groups}{error}
            = !defined $ret
            ? ( MT::Auth->errstr || 'LDAPGroupIdAttribute or LDAPGroupNameAttribute is not set.' )
            : undef;
        delete $res{groups}{error} unless defined $res{groups}{error};
    }

    my ( $au, $ag ) = ( _snapshot_users(), _snapshot_groups() );
    if ($users) {
        my ( $c, $ch, $r ) = _diff( $bu, $au );
        @{ $res{users} }{qw(created changed removed)} = ( $c, $ch, $r );
    }
    if ($groups) {
        my ( $c, $ch, $r ) = _diff( $bg, $ag );
        @{ $res{groups} }{qw(created changed removed)} = ( $c, $ch, $r );
    }
    my $logs = _logs_since($mark);
    $res{logs} = $logs;
    my $failed = grep { $_->{level} eq 'error' } @$logs;
    $failed += grep { $res{$_} && $res{$_}{status} ne 'success' } qw(users groups);
    # 本体は失敗してもログに残すだけで success を返す。ここではログの失敗も結果に数える
    $res{status} = $failed ? 'failed' : 'success';
    \%res;
}

1;
