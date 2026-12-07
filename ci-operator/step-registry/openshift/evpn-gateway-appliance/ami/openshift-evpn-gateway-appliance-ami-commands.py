#!/usr/bin/env python3
import base64
import ipaddress
import json
import os
import re
import subprocess
import time
from pathlib import Path

TEMPLATE = """AWSTemplateFormatVersion: '2010-09-09'
Parameters:
  Vpc: {Type: 'AWS::EC2::VPC::Id'}
Resources:
  Staging:
    Type: AWS::S3::Bucket
    Properties:
      PublicAccessBlockConfiguration: {BlockPublicAcls: true, BlockPublicPolicy: true, IgnorePublicAcls: true, RestrictPublicBuckets: true}
      LifecycleConfiguration:
        Rules:
        - Id: ExpireImport
          Status: Enabled
          ExpirationInDays: 1
          AbortIncompleteMultipartUpload: {DaysAfterInitiation: 1}
  ImportRole:
    Type: AWS::IAM::Role
    Properties:
      AssumeRolePolicyDocument:
        Version: '2012-10-17'
        Statement:
        - Effect: Allow
          Principal: {Service: vmie.amazonaws.com}
          Action: sts:AssumeRole
          Condition:
            StringEquals: {'sts:ExternalId': vmimport, 'aws:SourceAccount': !Ref 'AWS::AccountId'}
      Policies:
      - PolicyName: ImportBaseline
        PolicyDocument:
          Version: '2012-10-17'
          Statement:
          - Effect: Allow
            Action: ['s3:GetBucketLocation', 's3:ListBucket']
            Resource: !GetAtt Staging.Arn
          - Effect: Allow
            Action: s3:GetObject
            Resource: !Sub '${Staging.Arn}/baseline.vmdk'
          - Effect: Allow
            Action: ['ec2:Describe*', 'ec2:CopySnapshot', 'ec2:ModifySnapshotAttribute', 'ec2:RegisterImage']
            Resource: '*'
  Peers:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: EGA private boot smoke instance
      VpcId: !Ref Vpc

Outputs:
  Bucket: {Value: !Ref Staging}
  Role: {Value: !Ref ImportRole}
  Group: {Value: !GetAtt Peers.GroupId}
"""


SMOKE = """#!/usr/bin/python3
import json
import subprocess

with open("/dev/ttyS0", "w", buffering=1) as console:
    try:
        status = json.loads(subprocess.check_output(["bootc", "status", "--json"]))
        digest = status["status"]["booted"]["image"]["imageDigest"]
        if digest != "EXPECTED_DIGEST":
            raise ValueError("unexpected booted digest: " + str(digest))
        for service in ("payload-load", "node-exporter"):
            subprocess.run(["systemctl", "is-active", service], check=True, stdout=console)
        subprocess.run(["podman", "image", "exists", "frr:embedded"], check=True)
        print("EGA_BOOT_PASS", digest, file=console)
    except Exception as error:
        print("EGA_BOOT_FAIL", error, file=console)
        raise
"""


def aws(*args):
    result = subprocess.check_output(["aws", *args, "--output", "json"])
    return json.loads(result) if result.strip() else None


def main():
    shared = Path(os.environ["SHARED_DIR"])
    artifacts = Path(os.environ["ARTIFACT_DIR"])
    os.environ["AWS_SHARED_CREDENTIALS_FILE"] = str(
        Path(os.environ["CLUSTER_PROFILE_DIR"]) / ".awscred"
    )
    os.environ["AWS_DEFAULT_REGION"] = os.environ["REGION"]
    stack = os.environ["NAMESPACE"] + "-ega-ami"
    work = (shared / "ega-builder-dir").read_text()
    digest = json.loads((shared / "ega-disks.json").read_text())["source_digest"]
    if not re.fullmatch(
        r"/var/tmp/ega-disks\.[a-zA-Z0-9]{8}", work
    ) or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        raise ValueError("Invalid disk build metadata")
    host = str(ipaddress.IPv4Address((shared / "public_address").read_text().strip()))
    ssh = ["ssh", "-F", shared / "ssh_config", "-o", "BatchMode=yes", host]
    builder = (shared / "aws-instance-id").read_text().strip()
    net = aws("ec2", "describe-instances", "--instance-ids", builder)["Reservations"][
        0
    ]["Instances"][0]
    aws(
        "cloudformation",
        "create-stack",
        "--stack-name",
        stack,
        "--capabilities",
        "CAPABILITY_IAM",
        "--template-body",
        TEMPLATE,
        "--parameters",
        "ParameterKey=Vpc,ParameterValue=" + net["VpcId"],
    )
    aws("cloudformation", "wait", "stack-create-complete", "--stack-name", stack)
    outputs = aws("cloudformation", "describe-stacks", "--stack-name", stack)["Stacks"][
        0
    ]["Outputs"]
    res = {v["OutputKey"]: v["OutputValue"] for v in outputs}
    bucket = res["Bucket"]
    key = "baseline.vmdk"
    print(f"Staging s3://{bucket}/{key} for {stack}", flush=True)
    aws("s3api", "put-object", "--bucket", bucket, "--key", key)
    aws("s3api", "delete-object", "--bucket", bucket, "--key", key)
    if aws("s3api", "list-objects-v2", "--bucket", bucket, "--prefix", key)["KeyCount"]:
        raise RuntimeError("S3 deletion probe left the staging key present")
    (expected,) = [
        line.split()[0]
        for line in (shared / "ega-checksums").read_text().splitlines()
        if line.split()[1] == "disk.vmdk"
    ]
    path = f"{work}/output/disk.vmdk"
    if (
        subprocess.check_output([*ssh, f"sudo sha256sum {path}"], text=True).split()[0]
        != expected
    ):
        raise ValueError("Builder VMDK checksum mismatch")
    with subprocess.Popen([*ssh, f"sudo cat {path}"], stdout=subprocess.PIPE) as src:
        try:
            subprocess.run(
                ["aws", "s3", "cp", "-", f"s3://{bucket}/{key}", "--only-show-errors"],
                stdin=src.stdout,
                check=True,
            )
        finally:
            src.stdout.close()
        if src.wait():
            raise RuntimeError("Builder VMDK transfer failed")
    task = aws(
        "ec2",
        "import-snapshot",
        "--description",
        stack,
        "--role-name",
        res["Role"],
        "--client-token",
        stack,
        "--disk-container",
        json.dumps(
            {"Format": "VMDK", "UserBucket": {"S3Bucket": bucket, "S3Key": key}}
        ),
    )["ImportTaskId"]
    for _ in range(240):
        detail = aws(
            "ec2", "describe-import-snapshot-tasks", "--import-task-ids", task
        )["ImportSnapshotTasks"][0]["SnapshotTaskDetail"]
        if detail["Status"] == "completed":
            break
        if detail["Status"] not in ("active", "pending"):
            raise RuntimeError(detail)
        time.sleep(20)
    else:
        raise TimeoutError(task)
    snapshot = detail["SnapshotId"]
    tags = f"Tags=[{{Key=ega-ci-run,Value={stack}}}]"
    ami = aws(
        "ec2",
        "register-image",
        "--name",
        stack,
        "--architecture",
        "x86_64",
        "--virtualization-type",
        "hvm",
        "--boot-mode",
        "uefi",
        "--ena-support",
        "--root-device-name",
        "/dev/sda1",
        "--block-device-mappings",
        f"DeviceName=/dev/sda1,Ebs={{SnapshotId={snapshot},VolumeType=gp3,DeleteOnTermination=true}}",
        "--tag-specifications",
        "ResourceType=image," + tags,
    )["ImageId"]
    aws("ec2", "wait", "image-available", "--image-ids", ami)
    user_data = SMOKE.replace("EXPECTED_DIGEST", digest)
    instance = aws(
        "ec2",
        "run-instances",
        "--image-id",
        ami,
        "--count",
        "1",
        "--instance-type",
        "m6i.large",
        "--client-token",
        stack,
        "--metadata-options",
        "HttpTokens=required",
        "--user-data",
        user_data,
        "--network-interfaces",
        f"DeviceIndex=0,SubnetId={net['SubnetId']},Groups={res['Group']},AssociatePublicIpAddress=false",
        "--tag-specifications",
        "ResourceType=instance," + tags,
        "ResourceType=volume," + tags,
    )["Instances"][0]["InstanceId"]
    (artifacts / "ega-ami.json").write_text(
        json.dumps(
            dict(ami=ami, snapshot=snapshot, instance=instance, source_digest=digest),
            indent=2,
        )
    )
    aws("ec2", "wait", "instance-running", "--instance-ids", instance)
    for _ in range(90):
        text = (
            aws("ec2", "get-console-output", "--instance-id", instance, "--latest").get(
                "Output"
            )
            or ""
        )
        if text and not any(c.isspace() for c in text):
            try:
                text = base64.b64decode(text, validate=True).decode(errors="replace")
            except ValueError:
                pass
        (artifacts / "boot-console.txt").write_text(text)
        if "EGA_BOOT_FAIL" in text:
            raise RuntimeError("Guest smoke check failed; see boot-console.txt")
        if f"EGA_BOOT_PASS {digest}" in text:
            aws("ec2", "wait", "instance-status-ok", "--instance-ids", instance)
            return
        time.sleep(10)
    raise TimeoutError(f"No guest boot verdict from {instance}")


if __name__ == "__main__":
    main()
