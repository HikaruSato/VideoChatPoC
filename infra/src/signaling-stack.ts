import {
  CfnOutput, Stack, Tags, type StackProps,
  aws_cloudfront as cloudfront,
  aws_cloudfront_origins as origins,
  aws_ec2 as ec2,
  aws_iam as iam,
  aws_s3_assets as assets,
} from 'aws-cdk-lib';
import type { Construct } from 'constructs';
import { fileURLToPath } from 'node:url';

interface SignalingStackProps extends StackProps {
  readonly availabilityZone: string;
}

const port = 8080;

export class SignalingStack extends Stack {
  constructor(scope: Construct, id: string, props: SignalingStackProps) {
    super(scope, id, props);
    Tags.of(this).add('Project', 'VideoChatPoC');

    const vpc = new ec2.Vpc(this, 'Vpc', {
      ipAddresses: ec2.IpAddresses.cidr('10.71.0.0/24'),
      availabilityZones: [props.availabilityZone],
      natGateways: 0,
      subnetConfiguration: [{ name: 'Signaling', subnetType: ec2.SubnetType.PRIVATE_ISOLATED, cidrMask: 27 }],
    });

    // CloudFront VPC origins require an attached IGW, even with no subnet route to it.
    const gateway = new ec2.CfnInternetGateway(this, 'OriginInternetGateway');
    const gatewayAttachment = new ec2.CfnVPCGatewayAttachment(this, 'AttachOriginInternetGateway', {
      vpcId: vpc.vpcId,
      internetGatewayId: gateway.ref,
    });

    const bundle = new assets.Asset(this, 'SignalingBundle', {
      path: fileURLToPath(new URL('../.build/signaling/', import.meta.url)),
    });
    const s3 = vpc.addGatewayEndpoint('S3', {
      service: ec2.GatewayVpcEndpointAwsService.S3,
      subnets: [{ subnetType: ec2.SubnetType.PRIVATE_ISOLATED }],
    });
    s3.addToPolicy(new iam.PolicyStatement({
      principals: [new iam.AnyPrincipal()],
      actions: ['s3:GetObject'],
      resources: [
        bundle.bucket.arnForObjects(bundle.s3ObjectKey),
        `arn:${this.partition}:s3:::al2023-repos-${this.region}-de612dc2/*`,
      ],
    }));

    const securityGroup = new ec2.SecurityGroup(this, 'OriginSecurityGroup', {
      vpc,
      allowAllOutbound: false,
      description: 'CloudFront VPC origin and Amazon S3 HTTPS',
    });
    const cloudFrontPrefix = ec2.PrefixList.fromLookup(this, 'CloudFrontOriginFacing', {
      prefixListName: 'com.amazonaws.global.cloudfront.origin-facing',
    });
    const s3Prefix = ec2.PrefixList.fromLookup(this, 'S3PrefixList', {
      prefixListName: `com.amazonaws.${this.region}.s3`,
    });
    securityGroup.addIngressRule(cloudFrontPrefix, ec2.Port.tcp(port), 'CloudFront origin-facing connections');
    securityGroup.addEgressRule(s3Prefix, ec2.Port.tcp(443), 'App bundle and Amazon Linux packages');

    const userData = ec2.UserData.forLinux();
    userData.addCommands(
      'set -euxo pipefail',
      // DNF processes more repository metadata than a t4g.nano can hold in RAM.
      'dd if=/dev/zero of=/var/videochat-bootstrap.swap bs=1M count=1024 status=none',
      'chmod 0600 /var/videochat-bootstrap.swap',
      'mkswap /var/videochat-bootstrap.swap',
      'swapon /var/videochat-bootstrap.swap',
      'dnf -y install nodejs24 unzip',
      'dnf clean all',
      'swapoff /var/videochat-bootstrap.swap',
      'rm /var/videochat-bootstrap.swap',
      'install -d -m 0755 /opt/videochat',
      `aws s3 cp '${bundle.s3ObjectUrl}' /tmp/videochat.zip --region '${this.region}' --only-show-errors`,
      'unzip -q /tmp/videochat.zip -d /opt/videochat',
      'rm /tmp/videochat.zip',
      `cat > /etc/systemd/system/videochat.service <<'SERVICE'
[Unit]
Description=VideoChat PoC signaling
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
DynamicUser=yes
WorkingDirectory=/opt/videochat
Environment=HOST=0.0.0.0
Environment=PORT=${port}
Environment=NODE_ENV=production
ExecStart=/usr/bin/node-24 /opt/videochat/dist/index.js
Restart=always
RestartSec=2
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
SERVICE`,
      'systemctl enable --now videochat.service',
      'if ! curl -fsS --retry 10 --retry-connrefused --max-time 30 http://127.0.0.1:8080/healthz; then',
      '  journalctl --no-pager -u videochat.service',
      '  exit 1',
      'fi',
    );

    const instance = new ec2.Instance(this, 'OriginInstance', {
      vpc,
      vpcSubnets: { subnetType: ec2.SubnetType.PRIVATE_ISOLATED },
      securityGroup,
      associatePublicIpAddress: false,
      instanceType: new ec2.InstanceType('t4g.nano'),
      machineImage: ec2.MachineImage.latestAmazonLinux2023({ cpuType: ec2.AmazonLinuxCpuType.ARM_64 }),
      creditSpecification: ec2.CpuCredits.STANDARD,
      requireImdsv2: true,
      userData,
      userDataCausesReplacement: true,
      blockDevices: [{
        deviceName: '/dev/xvda',
        volume: ec2.BlockDeviceVolume.ebs(8, {
          encrypted: true,
          volumeType: ec2.EbsDeviceVolumeType.GP3,
          deleteOnTermination: true,
        }),
      }],
    });
    const instanceResource = instance.node.defaultChild as ec2.CfnInstance;
    instanceResource.node.addDependency(gatewayAttachment, s3);
    bundle.bucket.grantRead(instance.role, bundle.s3ObjectKey).applyBefore(instanceResource);

    // A VPC origin cannot be edited while the distribution references it.
    // Version it with the instance so CloudFormation can switch to a new origin.
    const origin = new cloudfront.VpcOrigin(this, `VpcOrigin${this.resolve(instanceResource.logicalId)}`, {
      endpoint: cloudfront.VpcOriginEndpoint.ec2Instance(instance),
      httpPort: port,
      protocolPolicy: cloudfront.OriginProtocolPolicy.HTTP_ONLY,
    });

    const distribution = new cloudfront.Distribution(this, 'Distribution', {
      comment: 'VideoChat PoC HTTPS and WSS',
      enableIpv6: true,
      priceClass: cloudfront.PriceClass.PRICE_CLASS_200,
      defaultBehavior: {
        origin: origins.VpcOrigin.withVpcOrigin(origin),
        cachePolicy: cloudfront.CachePolicy.CACHING_DISABLED,
        originRequestPolicy: cloudfront.OriginRequestPolicy.ALL_VIEWER,
        viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.HTTPS_ONLY,
      },
    });

    new CfnOutput(this, 'BrowserUrl', { value: `https://${distribution.distributionDomainName}` });
    new CfnOutput(this, 'WebSocketUrl', { value: `wss://${distribution.distributionDomainName}/ws` });
    new CfnOutput(this, 'OriginInstanceId', { value: instance.instanceId });
  }
}
