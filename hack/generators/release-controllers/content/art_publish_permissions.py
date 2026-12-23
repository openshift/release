

def add_art_publish(gendoc):
    config = gendoc.context

    gendoc.append({
        'apiVersion': 'v1',
        'kind': 'ServiceAccount',
        'metadata': {
            'name': 'art-publish',
            'namespace': 'ocp'
        }
    })

    gendoc.append({
        'apiVersion': 'v1',
        'kind': 'Secret',
        'metadata': {
            'name': 'art-publish-secret',
            'namespace': 'ocp',
            'annotations': {
                'kubernetes.io/service-account.name': 'art-publish'
            }
        },
        'type': 'kubernetes.io/service-account-token'
    }, comment='Long lived API token for art-publish')

    gendoc.append_all([{
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'Role',
        'metadata': {
            'name': 'art-manage-art-equivalent-buildconfigs',
            'namespace': 'ci'
        },
        'rules': [{
            'apiGroups': ['build.openshift.io', 'apps', 'extensions'],
            'resources': ['buildconfigs', 'buildconfigs/instantiate', 'builds', 'builds/log', 'daemonsets'],
            'verbs': ['create', 'get', 'list', 'watch', 'update', 'patch']
        }]
    }, {
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-manage-art-equivalent-buildconfigs',
            'namespace': 'ci'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'Role',
            'name': 'art-manage-art-equivalent-buildconfigs'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    }], comment='''Allow ART to create buildconfigs to manifest ART equivalent images for upstream CI.
Also permit the creation of daemonsets to ensure kubelet does not gc builder images from nodes (bug
in 3.11).''')

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-publish',
            'namespace': 'openshift'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'ClusterRole',
            'name': 'system:image-builder'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    }, comment='Allow ART to mirror images to the openshift namespace so ci-build-root "release" images can be pushed')

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'Role',
        'metadata': {
            'name': 'art-publish-modify-release',
            'namespace': 'openshift'
        },
        'rules': [
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreams'],
                'verbs': ['get', 'list', 'watch', 'update', 'patch']
            },
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreamimports'],
                'verbs': ['create']
            },
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreamtags'],
                'verbs': ['get', 'list', 'watch', 'update', 'patch', 'delete']
            }
        ]
    })

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-publish-modify-release',
            'namespace': 'openshift'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'Role',
            'name': 'art-publish-modify-release'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    })

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-publish',
            'namespace': 'origin'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'ClusterRole',
            'name': 'system:image-builder'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    }, comment='Allow ART to mirror images to the origin namespace so that OKD images can be provided')

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'Role',
        'metadata': {
            'name': 'art-publish-modify-release',
            'namespace': 'origin'
        },
        'rules': [
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreams'],
                'verbs': ['get', 'list', 'watch', 'update', 'patch']
            },
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreamimports'],
                'verbs': ['create']
            },
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreamtags'],
                'verbs': ['get', 'list', 'watch', 'update', 'patch', 'delete']
            }
        ]
    })

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-publish-modify-release',
            'namespace': 'origin'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'Role',
            'name': 'art-publish-modify-release'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    })

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-publish',
            'namespace': 'origin-arm64'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'ClusterRole',
            'name': 'system:image-builder'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    }, comment='Allow ART to mirror images to the origin-arm64 namespace so that OKD ARM64 images can be provided')

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'Role',
        'metadata': {
            'name': 'art-publish-modify-release',
            'namespace': 'origin-arm64'
        },
        'rules': [
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreams'],
                'verbs': ['get', 'list', 'watch', 'update', 'patch']
            },
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreamimports'],
                'verbs': ['create']
            },
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreamtags'],
                'verbs': ['get', 'list', 'watch', 'update', 'patch', 'delete']
            }
        ]
    })

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-publish-modify-release',
            'namespace': 'origin-arm64'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'Role',
            'name': 'art-publish-modify-release'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    })

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-publish',
            'namespace': 'ocp-priv'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'ClusterRole',
            'name': 'system:image-builder'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    }, comment='Allow ART to mirror images to the ocp-priv namespace so 4.x:base images can be pushed')

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'Role',
        'metadata': {
            'name': 'art-publish-modify-release',
            'namespace': 'ocp-priv'
        },
        'rules': [
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreams'],
                'verbs': ['get', 'list', 'watch', 'update', 'patch']
            },
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreamimports'],
                'verbs': ['create']
            },
            {
                'apiGroups': ['image.openshift.io'],
                'resources': ['imagestreamtags'],
                'verbs': ['get', 'list', 'watch', 'update', 'patch', 'delete']
            }
        ]
    })

    gendoc.append({
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-publish-modify-release',
            'namespace': 'ocp-priv'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'Role',
            'name': 'art-publish-modify-release'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    })

    gendoc.append_all([{
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'Role',
        'metadata': {
            'name': 'art-prowjob',
            'namespace': 'ci'
        },
        'rules': [{
            'apiGroups': ['prow.k8s.io'],
            'resources': ['prowjobs'],
            'verbs': ['create', 'get', 'list', 'watch', 'update', 'patch']
        }]
    }, {
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'RoleBinding',
        'metadata': {
            'name': 'art-create-prowjobs',
            'namespace': 'ci'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'Role',
            'name': 'art-prowjob'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    }], comment='Allow ART to create prowjobs in the ci namespace for running upgrade tests')

    gendoc.append_all([{
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'ClusterRole',
        'metadata': {
            'name': 'art-publish-release-admin',
            'namespace': 'ocp'
        },
        'rules': [
            {
                'apiGroups': ['config.openshift.io'],
                'resources': ['clusterversions'],
                'verbs': ['get', 'list', 'watch']
            },
            {
                'apiGroups': ['release.openshift.io'],
                'resources': ['releasepayloads'],
                'verbs': ['get', 'list', 'patch', 'update', 'watch']
            }
        ]
    }, {
        'apiVersion': 'rbac.authorization.k8s.io/v1',
        'kind': 'ClusterRoleBinding',
        'metadata': {
            'name': 'art-publish-release-admin-binding',
            'namespace': 'ocp'
        },
        'roleRef': {
            'apiGroup': 'rbac.authorization.k8s.io',
            'kind': 'ClusterRole',
            'name': 'art-publish-release-admin'
        },
        'subjects': [{
            'kind': 'ServiceAccount',
            'name': 'art-publish',
            'namespace': 'ocp'
        }]
    }], comment='Allow ART to patch releases (accept/reject) in the ocp namespace')

    for private in (False, True):
        for arch in config.arches:

            gendoc.append({
                'apiVersion': 'v1',
                'kind': 'Namespace',
                'metadata': {
                    'name': f'ocp{config.get_suffix(arch, private)}'
                }
            })

            gendoc.append_all([{
                'apiVersion': 'rbac.authorization.k8s.io/v1',
                'kind': 'Role',
                'metadata': {
                    'name': 'art-publish-read-jobs',
                    'namespace': f'ci-release{config.get_suffix(arch, private)}'
                },
                'rules': [{
                    'apiGroups': ['batch'],
                    'resources': ['jobs'],
                    'verbs': ['get', 'list', 'watch']
                }, {
                    'apiGroups': [''],
                    'resources': ['pods'],
                    'verbs': ['get', 'list', 'watch']
                }, {
                    'apiGroups': [''],
                    'resources': ['pods/log'],
                    'verbs': ['get']
                }]
            }, {
                'apiVersion': 'rbac.authorization.k8s.io/v1',
                'kind': 'RoleBinding',
                'metadata': {
                    'name': 'art-publish-read-jobs',
                    'namespace': f'ci-release{config.get_suffix(arch, private)}'
                },
                'roleRef': {
                    'apiGroup': 'rbac.authorization.k8s.io',
                    'kind': 'Role',
                    'name': 'art-publish-read-jobs'
                },
                'subjects': [{
                    'kind': 'ServiceAccount',
                    'name': 'art-publish',
                    'namespace': 'ocp'
                }]
            }], comment='Allow ART to read jobs, pods, and pod logs in the CI jobs namespace')

            for major_minor in config.releases:
                # Private numeric streams follow their public counterparts so
                # openshift-priv jobs keep resolving components after ART
                # stops syncing private release branches (DPTP-5678 / ART-27410).
                stream_metadata = {
                    'name': major_minor,
                    'namespace': f'ocp{config.get_suffix(arch, private)}'
                }
                if private:
                    public_ns = f'ocp{config.get_arch_suffix(arch)}'
                    stream_metadata['annotations'] = {
                        'com.redhat.testplatform.openshift/base': f'{public_ns}:{major_minor}'
                    }
                gendoc.append({
                    'apiVersion': 'image.openshift.io/v1',
                    'kind': 'ImageStream',
                    'metadata': stream_metadata
                })
                gendoc.append({
                    'apiVersion': 'image.openshift.io/v1',
                    'kind': 'ImageStream',
                    'metadata': {
                        'name': f'{major_minor}-art-latest{config.get_suffix(arch, private)}',
                        'namespace': f'ocp{config.get_suffix(arch, private)}'
                    }
                })

            gendoc.append({
                'apiVersion': 'rbac.authorization.k8s.io/v1',
                'kind': 'Role',
                'metadata': {
                    'name': 'art-publish-modify-release',
                    'namespace': f'ocp{config.get_suffix(arch, private)}'
                },
                'rules': [
                    {
                        'apiGroups': ['image.openshift.io'],
                        'resources': ['imagestreams'],
                        'verbs': ['get', 'list', 'watch', 'update', 'patch']
                    },
                    {
                        'apiGroups': ['image.openshift.io'],
                        'resources': ['imagestreamimports'],
                        'verbs': ['create']
                    },
                    {
                        'apiGroups': ['image.openshift.io'],
                        'resources': ['imagestreamtags'],
                        'verbs': ['get', 'list', 'watch', 'update', 'patch', 'delete']
                    }
                ]
            })

            gendoc.append({
                'apiVersion': 'rbac.authorization.k8s.io/v1',
                'kind': 'Role',
                'metadata': {
                    'name': 'art-backup-upgrade-graph',
                    'namespace': f'ocp{config.get_suffix(arch, private)}'
                },
                'rules': [{
                    'apiGroups': [''],
                    'resourceNames': ['release-upgrade-graph'],
                    'resources': ['secrets'],
                    'verbs': ['get']
                }]
            })

            gendoc.append({
                'apiVersion': 'rbac.authorization.k8s.io/v1',
                'kind': 'RoleBinding',
                'metadata': {
                    'name': 'art-publish-modify-release',
                    'namespace': f'ocp{config.get_suffix(arch, private)}'
                },
                'roleRef': {
                    'apiGroup': 'rbac.authorization.k8s.io',
                    'kind': 'Role',
                    'name': 'art-publish-modify-release'
                },
                'subjects': [{
                    'kind': 'ServiceAccount',
                    'name': 'art-publish',
                    'namespace': 'ocp'
                }]
            })

            gendoc.append({
                'apiVersion': 'rbac.authorization.k8s.io/v1',
                'kind': 'RoleBinding',
                'metadata': {
                    'name': 'art-backup-upgrade-graph',
                    'namespace': f'ocp{config.get_suffix(arch, private)}'
                },
                'roleRef': {
                    'apiGroup': 'rbac.authorization.k8s.io',
                    'kind': 'Role',
                    'name': 'art-backup-upgrade-graph'
                },
                'subjects': [{
                    'kind': 'ServiceAccount',
                    'name': 'art-publish',
                    'namespace': 'ocp'
                }]
            })

            gendoc.append({
                'apiVersion': 'rbac.authorization.k8s.io/v1',
                'kind': 'RoleBinding',
                'metadata': {
                    'name': 'art-publish',
                    'namespace': f'ocp{config.get_suffix(arch, private)}'
                },
                'roleRef': {
                    'apiGroup': 'rbac.authorization.k8s.io',
                    'kind': 'ClusterRole',
                    'name': 'system:image-builder'
                },
                'subjects': [{
                    'kind': 'ServiceAccount',
                    'name': 'art-publish',
                    'namespace': 'ocp'
                }]
            })
