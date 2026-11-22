import { App } from 'aws-cdk-lib';
import { SignalingStack } from './signaling-stack.js';

const app = new App();
const account = process.env.CDK_DEFAULT_ACCOUNT;
const region = process.env.CDK_DEFAULT_REGION ?? 'ap-northeast-1';
const availabilityZone: unknown = app.node.tryGetContext('availabilityZone');

if (!account) throw new Error('Select an AWS profile before running CDK.');
if (typeof availabilityZone !== 'string' || !availabilityZone.startsWith(region)) {
  throw new Error('Set -c availabilityZone=<a CloudFront VPC origin AZ in the target region>.');
}

new SignalingStack(app, 'VideoChatPoC', {
  env: { account, region },
  availabilityZone,
  description: 'VideoChat PoC signaling and browser client',
});
