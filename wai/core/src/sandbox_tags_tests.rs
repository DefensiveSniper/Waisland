use super::permission_profile_sandbox_tag;
use pretty_assertions::assert_eq;
use wai_protocol::models::ManagedFileSystemPermissions;
use wai_protocol::models::PermissionProfile;
use wai_protocol::permissions::NetworkSandboxPolicy;
use wai_sandboxing::SandboxType;
use wai_sandboxing::get_platform_sandbox;

#[test]
fn default_linux_sandbox_uses_platform_sandbox_tag() {
    let actual = permission_profile_sandbox_tag(
        &PermissionProfile::read_only(),
        /*enforce_managed_network*/ false,
    );
    let expected = get_platform_sandbox()
        .map(SandboxType::as_metric_tag)
        .unwrap_or("none");
    assert_eq!(actual, expected);
}

#[test]
fn profile_sandbox_tag_distinguishes_disabled_from_external() {
    assert_eq!(
        permission_profile_sandbox_tag(
            &PermissionProfile::Disabled,
            /*enforce_managed_network*/ false,
        ),
        "none"
    );
    assert_eq!(
        permission_profile_sandbox_tag(
            &PermissionProfile::External {
                network: NetworkSandboxPolicy::Restricted,
            },
            /*enforce_managed_network*/ false,
        ),
        "external"
    );
}

#[test]
fn managed_network_enforcement_tags_unrestricted_profiles_as_sandboxed() {
    let profile = PermissionProfile::Managed {
        file_system: ManagedFileSystemPermissions::Unrestricted,
        network: NetworkSandboxPolicy::Enabled,
    };
    let expected = get_platform_sandbox()
        .map(SandboxType::as_metric_tag)
        .unwrap_or("none");

    assert_eq!(
        permission_profile_sandbox_tag(&profile, /*enforce_managed_network*/ true,),
        expected
    );
}
